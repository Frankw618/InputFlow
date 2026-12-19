import AppKit
import AXSwift
import Combine
import CombineExt

extension ApplicationObservation {
    static func floatingWindowChanges<Application: Equatable>(
        applications: AnyPublisher<[Application], Never>,
        bundleIdentifier: @escaping (Application) -> String?,
        observe: @escaping (Application, [AXNotification]) -> AnyPublisher<Void, Never>
    ) -> AnyPublisher<Void, Never> {
        applications
            .map { $0.filter { NSApplication.isFloatingApp(bundleIdentifier($0)) } }
            .removeDuplicates()
            .flatMapLatest { apps in
                let changes = Publishers.MergeMany(apps.map {
                    observe($0, [
                        .windowCreated, .uiElementDestroyed,
                        .focusedWindowChanged, .mainWindowChanged, .focusedUIElementChanged,
                    ])
                }).eraseToAnyPublisher()

                // A reused nonactivating panel need not be created again.
                // Creation/closing can also precede the system's focus update:
                // sample once now and once after focus has settled. A newer
                // event or application-list change cancels the old recheck.
                return coalescedChanges(changes)
                    .map {
                        Just(())
                            .append(Just(()).delay(for: .milliseconds(80), scheduler: RunLoop.main))
                    }
                    .switchToLatest()
            }
            .eraseToAnyPublisher()
    }
}

extension ApplicationVM {
    static func createWindowAXNotificationPublisher(
        isEnabled: Bool
    ) -> AnyPublisher<Void, Never> {
        guard isEnabled else { return Empty().eraseToAnyPublisher() }
        return ApplicationObservation.floatingWindowChanges(
            applications: NSWorkspace.shared.publisher(for: \.runningApplications).eraseToAnyPublisher(),
            bundleIdentifier: { $0.bundleIdentifier },
            observe: { app, notifications in
                app.watchAX(notifications, [.application, .window])
                    .handleEvents(receiveOutput: { event in
                        InputSourceDiagnostics.record(
                            "application.floatingEvent bundle=\(app.bundleIdentifier ?? "unknown") notification=\(event.notification.rawValue)"
                        )
                    })
                    .map { _ in () }
                    .eraseToAnyPublisher()
            }
        )
    }
}
