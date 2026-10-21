import AppKit
import AXSwift
import Combine
import CombineExt

/// The observation pipeline is shared with injected, pure-value tests. A fresh
/// configuration cancels old observers and immediately seeds the current app.
@MainActor
enum ApplicationObservation {
    static func updates<Configuration: Equatable, Application: Equatable, Context>(
        configurations: AnyPublisher<Configuration, Never>,
        events: @escaping (Configuration) -> AnyPublisher<Void, Never>,
        currentApplication: @escaping (Configuration) -> Application?,
        observe: @escaping (Application, Configuration) -> AnyPublisher<Context, Never>
    ) -> AnyPublisher<Context, Never> {
        configurations.removeDuplicates()
            .flatMapLatest { configuration in
                events(configuration)
                    .prepend(())
                    .map { currentApplication(configuration) }
                    .removeDuplicates()
                    .flatMapLatest { app -> AnyPublisher<Context, Never> in
                        guard let app else { return Empty().eraseToAnyPublisher() }
                        return observe(app, configuration)
                    }
            }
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

    init(preferencesVM: PreferencesVM) {
        self.preferencesVM = preferencesVM
        watchApplicationChange()
        watchRuntimeRuleChange()
        AppsDiff.publisher(preferencesVM: preferencesVM).assign(to: &$appsDiff)
    }

    private func watchApplicationChange() {
        let workspace = NSWorkspace.shared.notificationCenter
        let activationEvents = Publishers.Merge(
            workspace.publisher(for: NSWorkspace.didActivateApplicationNotification).map { _ in () },
            workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification).map { _ in () }
        ).eraseToAnyPublisher()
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
                        .map { _ in () }
                ).eraseToAnyPublisher()
            },
            currentApplication: { configuration in
                let frontmost = NSWorkspace.shared.frontmostApplication
                guard frontmost?.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                      configuration.usesAccessibility else { return frontmost }
                AXUIElementSetMessagingTimeout(systemWideElement.element, 0.1)
                guard let element: UIElement = try? systemWideElement.attribute(.focusedApplication),
                      let pid = try? element.pid() else { return frontmost }
                return NSRunningApplication(processIdentifier: pid)
            },
            observe: { [weak self] app, configuration -> AnyPublisher<AppKind, Never> in
                guard let preferencesVM = self?.preferencesVM else { return Empty().eraseToAnyPublisher() }
                guard configuration.usesAccessibility,
                      let bundleID = app.bundleIdentifier,
                      configuration.enabledBrowserIDs.contains(bundleID)
                else { return Just(AppKind.from(app, preferencesVM: preferencesVM)).eraseToAnyPublisher() }

                app.activateAccessibilities()
                return Timer.interval(seconds: 1)
                    .prepend(Date())
                    .compactMap { _ in app.focusedUIElement(preferencesVM: preferencesVM) }
                    .first()
                    .flatMapLatest { _ in
                        app.watchAX([
                            .focusedUIElementChanged, .titleChanged, .windowCreated,
                        ], [.application, .window])
                            .filter { $0.notification != .windowCreated }
                            .map { $0.runningApp }
                    }
                    .prepend(app)
                    .map { AppKind.from($0, preferencesVM: preferencesVM) }
                    .eraseToAnyPublisher()
            }
        )
        .removeDuplicates(by: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) })
        .sink { [weak self] in self?.appKind = $0 }
        .store(in: cancelBag)
    }

    private func watchRuntimeRuleChange() {
        preferencesVM.runtimeRuleChanges
            .compactMap { [weak self] _ -> AppKind? in
                guard let self else { return nil }
                return AppKind.from(self.appKind?.getApp() ?? NSWorkspace.shared.frontmostApplication,
                                    preferencesVM: self.preferencesVM)
            }
            .sink { [weak self] in self?.appKind = $0 }
            .store(in: cancelBag)
    }
}
