import AppKit
import AXSwift
import Combine
import CombineExt

private func notify(
    _ observer: Observer,
    _ validRoles: [Role],
    _ element: UIElement,
    _ notifications: [AXNotification]
) throws -> AXObservationRegistration {
    AXUIElementSetMessagingTimeout(element.element, 0.1)
    guard let role = try element.role() else { return .retry }
    guard validRoles.contains(role) else { return .unavailable }
    return AXNotificationRegistrations.register(
        notifications,
        add: { event in
            do {
                try observer.addNotification(event, forElement: element)
                InputSourceDiagnostics.record("ax.add role=\(role.rawValue) event=\(event.rawValue) ok")
            } catch {
                let code = (error as? AXError)?.rawValue ?? 0
                InputSourceDiagnostics.record("ax.add role=\(role.rawValue) event=\(event.rawValue) error=\(code)")
                throw error
            }
        },
        remove: { try observer.removeNotification($0, forElement: element) }
    )
}

extension NSRunningApplication {
    typealias WatchAXOutput = (
        runningApp: NSRunningApplication, notification: AXNotification?, isInitial: Bool
    )

    func watchAX(
        _ notifications: [AXNotification],
        _ validRoles: [Role],
        earlySnapshot: Bool = false,
        windowReplaced: @escaping () -> Void = {}
    ) -> AnyPublisher<WatchAXOutput, Never> {
        guard processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return Empty().eraseToAnyPublisher()
        }
        return AnyPublisher.create { [weak self] observer in
            let initialRefresh = AXObservationInitialRefresh(earlySnapshot: earlySnapshot) { [weak self] in
                guard let self else { return }
                observer.send((self, nil, true))
            }
            let connection = AXObservationRetry { [weak self] in
                guard let runningApplication = self, !runningApplication.isTerminated else { return .unavailable }
                runningApplication.enableChromeAccessibilityIfNeeded()
                guard let app = Application(runningApplication) else { return .retry }

                AXUIElementSetMessagingTimeout(app.element, 0.1)
                initialRefresh.start()
                let session = AXObservationSession<UIElement>(windowReplaced: windowReplaced)
                let tracksFocusedWindow = validRoles.contains(.window)
                func currentWindow() throws -> UIElement? {
                    guard tracksFocusedWindow else { return nil }
                    do { return try app.attribute(.focusedWindow) }
                    catch AXError.noValue { return nil }
                    catch AXError.attributeUnsupported { return nil }
                    catch {
                        InputSourceDiagnostics.record("ax.window pid=\(runningApplication.processIdentifier) error=\((error as? AXError)?.rawValue ?? 0)")
                        throw error
                    }
                }

                // AXSwift's Application.createObserver traps on some AX
                // failures. Permission and process races must remain recoverable.
                let callback: Observer.Callback = { [weak session] _, element, event in
                    guard session != nil else { return }
                    let windowChanged = event == .focusedWindowChanged || event == .mainWindowChanged
                        || event == .windowCreated || event == .uiElementDestroyed
                    let canRecoverWindow = session?.hasWindow == false && event == .focusedUIElementChanged
                    if tracksFocusedWindow && (windowChanged || canRecoverWindow) {
                        session?.refreshWindow {
                            guard event == .windowCreated else { return nil }
                            AXUIElementSetMessagingTimeout(element.element, 0.1)
                            return (try? element.role()) == .window ? element : nil
                        }
                    }

                    observer.send((runningApplication, event, false))
                }
                let appObserver: Observer
                do {
                    appObserver = try Observer(
                        processID: runningApplication.processIdentifier, callback: callback
                    )
                } catch {
                    InputSourceDiagnostics.record("ax.observer pid=\(runningApplication.processIdentifier) error=\((error as? AXError)?.rawValue ?? 0)")
                    initialRefresh.didFinishRegistration(false)
                    throw error
                }

                InputSourceDiagnostics.record("ax.observer pid=\(runningApplication.processIdentifier) connected")
                session.start(
                    registerApplication: { try notify(appObserver, validRoles, app, notifications) },
                    currentWindow: currentWindow,
                    registerWindow: { try notify(appObserver, validRoles, $0, notifications) },
                    registrationDidFinish: { status in
                        InputSourceDiagnostics.record("ax.status pid=\(runningApplication.processIdentifier) scope=\(status.scope) registered=\(status.isRegistered) retry=\(status.needsRetry)")
                        initialRefresh.didFinishRegistration(status)
                    }
                )

                return .connected {
                    session.cancel()
                    appObserver.stop()
                }
            }
            // Create's factory runs before downstream receives its subscription.
            // Start on the next main-queue turn so the early initial event can
            // reach its subscriber before synchronous registration begins.
            let startup = AXObservationRetry.scheduleOnMain(after: 0) { connection.start() }
            return AnyCancellable {
                startup.cancel()
                initialRefresh.cancel()
                connection.cancel()
            }
        }
    }
}
