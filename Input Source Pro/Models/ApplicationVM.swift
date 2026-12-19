import AppKit
import AXSwift
import Combine
import CombineExt

/// The observation pipeline is shared with injected, pure-value tests. A fresh
/// configuration cancels old observers and immediately seeds the current app.
@MainActor
enum ApplicationObservation {
    static func currentApplication<Application>(
        frontmost: Application?,
        usesAccessibility: Bool,
        readFocused: () -> Application?
    ) -> Application? {
        guard usesAccessibility else { return frontmost }
        return readFocused() ?? frontmost
    }

    static func updates<Configuration: Equatable, Application: Equatable, Context>(
        configurations: AnyPublisher<Configuration, Never>,
        events: @escaping (Configuration) -> AnyPublisher<Void, Never>,
        currentApplication: @escaping (Configuration) -> Application?,
        observe: @escaping (Application, Configuration) -> AnyPublisher<Context, Never>
    ) -> AnyPublisher<Context?, Never> {
        configurations.removeDuplicates()
            .flatMapLatest { configuration in
                events(configuration)
                    .prepend(())
                    .map { currentApplication(configuration) }
                    // Space changes, wake and reactivation can replace the
                    // focused window without changing the application process.
                    .flatMapLatest { app -> AnyPublisher<Context?, Never> in
                        guard let app else { return Just(nil).eraseToAnyPublisher() }
                        return observe(app, configuration).map(Optional.some).eraseToAnyPublisher()
                    }
            }
            .eraseToAnyPublisher()
    }

    static func contexts<Context>(
        observations: AnyPublisher<Context?, Never>,
        forcedRefreshes: AnyPublisher<Context?, Never>,
        sameContext: @escaping (Context, Context) -> Bool
    ) -> AnyPublisher<Context?, Never> {
        Publishers.Merge(
            observations.map { ContextSample(value: $0, isForced: false) },
            forcedRefreshes.map { ContextSample(value: $0, isForced: true) }
        )
            .removeDuplicates(by: { previous, current in
                // Rule changes must reapply even an unchanged URL, and must
                // update the baseline used by subsequent Accessibility samples.
                guard !current.isForced else { return false }
                switch (previous.value, current.value) {
                case (nil, nil): return true
                case let (previous?, current?): return sameContext(previous, current)
                default: return false
                }
            })
            .map(\.value)
            .eraseToAnyPublisher()
    }

    static func browserChanges<Application>(
        _ observations: AnyPublisher<(application: Application, isInitial: Bool), Never>,
        retaining owner: AnyObject? = nil
    ) -> AnyPublisher<Application, Never> {
        AnyPublisher.create { observer in
            // One upstream subscription makes cancellation reach the AX session.
            // Initial/recovery snapshots stay immediate; only real event bursts
            // are coalesced. Do not split the upstream through multicast.
            let changes = PassthroughSubject<Application, Never>()
            let coalesced = coalescedChanges(changes.eraseToAnyPublisher())
                .sink { observer.send($0) }
            let connection = observations.sink { sample in
                if sample.isInitial {
                    observer.send(sample.application)
                } else {
                    changes.send(sample.application)
                }
            }
            return AnyCancellable {
                // AX startup is deferred and uses weak application references.
                // Keep the temporary NSRunningApplication alive before the
                // first snapshot, throughout retries, and until cancellation.
                withExtendedLifetime(owner) {
                    connection.cancel()
                    coalesced.cancel()
                }
            }
        }
    }

    private struct ContextSample<Context> {
        let value: Context?
        let isForced: Bool
    }

    /// Keep the last event in a burst without delaying forever while a browser
    /// continuously updates its title. Cancellation discards pending old tabs.
    static func coalescedChanges<Event>(
        _ events: AnyPublisher<Event, Never>
    ) -> AnyPublisher<Event, Never> {
        events.throttle(for: .milliseconds(40), scheduler: RunLoop.main, latest: true)
            .eraseToAnyPublisher()
    }
}

@MainActor
final class ApplicationVM: ObservableObject {
    @Published private(set) var appKind: AppKind? = nil
    @Published private(set) var appsDiff: AppsDiff<NSRunningApplication> = .empty

    private let cancelBag = CancelBag()
    let preferencesVM: PreferencesVM

    private struct ObservationConfiguration: Equatable {
        let usesAccessibility: Bool
        let enabledBrowserIDs: Set<String>
    }

    struct SwitchingPreferences: Equatable {
        let defaultKeyboardID: String
        let addressKeyboardID: String
        let restoresPreviousKeyboard: Bool

        init(_ preferences: Preferences) {
            defaultKeyboardID = preferences.systemWideDefaultKeyboardId
            addressKeyboardID = preferences.browserAddressDefaultKeyboardId
            restoresPreviousKeyboard = preferences.isRestorePreviouslyUsedInputSource
        }
    }

    init(preferencesVM: PreferencesVM) {
        self.preferencesVM = preferencesVM
        watchContextChanges()
        AppsDiff<NSRunningApplication>.publisher().assign(to: &$appsDiff)
    }

    private func watchContextChanges() {
        ApplicationObservation.contexts(
            observations: applicationChanges(),
            forcedRefreshes: runtimeRuleChanges(),
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .sink { [weak self] context in
            if let context {
                InputSourceDiagnostics.record(
                    "application.observed bundle=\(context.getApp().bundleIdentifier ?? "unknown") pid=\(context.getApp().processIdentifier) addressBar=\(context.getBrowserInfo()?.isFocusedOnAddressBar == true) unresolvedWebsite=\(context.isUnresolvedWebsite)"
                )
            } else {
                InputSourceDiagnostics.record("application.observed none")
            }
            self?.appKind = context
        }
        .store(in: cancelBag)
    }

    private func applicationChanges() -> AnyPublisher<AppKind?, Never> {
        let workspace = NSWorkspace.shared.notificationCenter
        let activationEvents = Publishers.MergeMany([
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ].map { workspace.publisher(for: $0).map { _ in () }.eraseToAnyPublisher() })
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
        let configurations = Publishers.CombineLatest(
            preferencesVM.$preferences,
            preferencesVM.permissionsVM.$isAccessibilityEnabled
        )
        .map { preferences, permitted in
            ObservationConfiguration(
                usesAccessibility: preferences.isEnhancedModeEnabled && permitted,
                enabledBrowserIDs: Set(Browser.allCases.filter { $0.isEnabled(in: preferences) }.map(\.rawValue))
            )
        }
        // @Published emits in willSet. Rebuild only after both model properties
        // contain the values that AppKind.from reads for its initial snapshot.
        .receive(on: DispatchQueue.main)
        .eraseToAnyPublisher()

        return ApplicationObservation.updates(
            configurations: configurations,
            events: { configuration in
                Publishers.Merge(
                    activationEvents,
                    Self.createWindowAXNotificationPublisher(isEnabled: configuration.usesAccessibility)
                ).eraseToAnyPublisher()
            },
            currentApplication: { configuration in
                // A panel can own keyboard focus even while the menu bar still
                // belongs to the host app, including InputFlow's own Settings.
                Self.currentApplication(configuration: configuration)
            },
            observe: { [weak self] app, configuration -> AnyPublisher<AppKind, Never> in
                guard let preferencesVM = self?.preferencesVM else { return Empty().eraseToAnyPublisher() }
                guard configuration.usesAccessibility,
                      let bundleID = app.bundleIdentifier,
                      configuration.enabledBrowserIDs.contains(bundleID)
                else { return Just(AppKind.from(app, preferencesVM: preferencesVM)).eraseToAnyPublisher() }

                return ApplicationObservation.browserChanges(
                    app.watchAX([
                        .focusedUIElementChanged, .focusedWindowChanged,
                        .mainWindowChanged, .titleChanged, .windowCreated,
                        .uiElementDestroyed,
                    ], [.application, .window], emitInitial: true)
                    .map { (application: $0.runningApp, isInitial: $0.isInitial) }
                    .eraseToAnyPublisher(),
                    retaining: app
                )
                .map { AppKind.from($0, preferencesVM: preferencesVM) }
                .eraseToAnyPublisher()
            }
        )
        .eraseToAnyPublisher()
    }

    private static func currentApplication(configuration: ObservationConfiguration) -> NSRunningApplication? {
        ApplicationObservation.currentApplication(
            frontmost: NSWorkspace.shared.frontmostApplication,
            usesAccessibility: configuration.usesAccessibility,
            readFocused: {
                AXUIElementSetMessagingTimeout(systemWideElement.element, 0.1)
                guard let element: UIElement = try? systemWideElement.attribute(.focusedApplication),
                      let pid = try? element.pid() else { return nil }
                return NSRunningApplication(processIdentifier: pid)
            }
        )
    }

    private func runtimeRuleChanges() -> AnyPublisher<AppKind?, Never> {
        let preferenceChanges = preferencesVM.$preferences
            .map(SwitchingPreferences.init)
            .removeDuplicates()
            .dropFirst()
            // @Published is willSet; evaluate rules after the new values and
            // restore-policy cache cleanup have been installed.
            .receive(on: DispatchQueue.main)
            .map { _ in () }
        return Publishers.Merge(preferencesVM.runtimeRuleChanges, preferenceChanges)
            .compactMap { [weak self] _ -> AppKind? in
                guard let self else { return nil }
                return AppKind.from(self.appKind?.getApp() ?? NSWorkspace.shared.frontmostApplication,
                                    preferencesVM: self.preferencesVM)
            }
            .map(Optional.some)
            .eraseToAnyPublisher()
    }
}
