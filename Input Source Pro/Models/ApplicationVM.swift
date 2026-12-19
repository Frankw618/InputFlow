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
    @Published private(set) var appsDiff: AppsDiff = .empty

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
        watchApplicationChange()
        watchRuntimeRuleChange()
        AppsDiff.publisher(preferencesVM: preferencesVM).assign(to: &$appsDiff)
    }

    private func watchApplicationChange() {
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

        ApplicationObservation.updates(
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

                return ApplicationObservation.coalescedChanges(
                    app.watchAX([
                        .focusedUIElementChanged, .focusedWindowChanged,
                        .mainWindowChanged, .titleChanged, .windowCreated,
                        .uiElementDestroyed,
                    ], [.application, .window], emitInitial: true)
                    .map { $0.runningApp }
                    .eraseToAnyPublisher()
                )
                    .prepend(app)
                    .map { AppKind.from($0, preferencesVM: preferencesVM) }
                    .eraseToAnyPublisher()
            }
        )
        .removeDuplicates(by: { previous, current in
            switch (previous, current) {
            case (nil, nil): return true
            case let (previous?, current?):
                return previous.isSameAppOrWebsite(with: current, detectAddressBar: true)
            default: return false
            }
        })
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

    private func watchRuntimeRuleChange() {
        let preferenceChanges = preferencesVM.$preferences
            .map(SwitchingPreferences.init)
            .removeDuplicates()
            .dropFirst()
            // @Published is willSet; evaluate rules after the new values and
            // restore-policy cache cleanup have been installed.
            .receive(on: DispatchQueue.main)
            .map { _ in () }
        Publishers.Merge(preferencesVM.runtimeRuleChanges, preferenceChanges)
            .compactMap { [weak self] _ -> AppKind? in
                guard let self else { return nil }
                return AppKind.from(self.appKind?.getApp() ?? NSWorkspace.shared.frontmostApplication,
                                    preferencesVM: self.preferencesVM)
            }
            .sink { [weak self] in self?.appKind = $0 }
            .store(in: cancelBag)
    }
}
