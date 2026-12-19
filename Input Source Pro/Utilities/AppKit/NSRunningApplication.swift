import AppKit
import AXSwift
import Combine

/// Registers independently so one unsupported event cannot suppress the rest.
/// Cancellation owns only successful registrations, including partial batches.
enum AXNotificationRegistrations {
    static func register<Notification: Equatable>(
        _ notifications: [Notification],
        add: (Notification) throws -> Void,
        remove: @escaping (Notification) throws -> Void
    ) -> AnyCancellable {
        var registered: [Notification] = []
        for notification in notifications where !registered.contains(notification) {
            do {
                try add(notification)
                registered.append(notification)
            } catch {
                continue
            }
        }
        return AnyCancellable {
            for notification in registered { try? remove(notification) }
        }
    }
}

/// Keeps one application registration and one current-window registration.
/// A transient missing window cancels stale callbacks without ending the session.
final class AXObservationSession<Window: Equatable> {
    private var applicationToken: AnyCancellable?
    private var windowToken: AnyCancellable?
    private var window: Window?
    private var registerWindow: ((Window) -> AnyCancellable)?

    var hasWindow: Bool { window != nil }

    func start(
        registerApplication: () -> AnyCancellable,
        currentWindow: () -> Window?,
        registerWindow: @escaping (Window) -> AnyCancellable,
        emitInitial: Bool,
        emit: () -> Void
    ) {
        cancel()
        self.registerWindow = registerWindow
        applicationToken = registerApplication()
        updateWindow(currentWindow())
        if emitInitial { emit() }
    }

    func updateWindow(_ newWindow: Window?) {
        guard let registerWindow, window != newWindow else { return }
        windowToken?.cancel()
        windowToken = nil
        window = newWindow
        if let newWindow { windowToken = registerWindow(newWindow) }
    }

    func cancel() {
        registerWindow = nil
        window = nil
        windowToken?.cancel()
        windowToken = nil
        applicationToken?.cancel()
        applicationToken = nil
    }

    deinit { cancel() }
}

private func notify(
    _ observer: Observer?,
    _ validRoles: [Role],
    _ element: UIElement,
    _ notifications: [AXNotification]
) -> AnyCancellable {
    AXUIElementSetMessagingTimeout(element.element, 0.1)
    guard let observer, let role = try? element.role(), validRoles.contains(role)
    else { return AnyCancellable {} }
    return AXNotificationRegistrations.register(
        notifications,
        add: { try observer.addNotification($0, forElement: element) },
        remove: { try observer.removeNotification($0, forElement: element) }
    )
}

extension NSRunningApplication {
    typealias WatchAXOutput = (runningApp: NSRunningApplication, notification: AXNotification)

    func watchAX(
        elm: UIElement? = nil,
        _ notifications: [AXNotification],
        _ validRoles: [Role],
        emitInitial: Bool = false
    ) -> AnyPublisher<WatchAXOutput, Never> {
        guard processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return Empty().eraseToAnyPublisher()
        }
        return Just(())
            .receive(on: DispatchQueue.main)
            .flatMapLatest { [weak self] _ -> AnyPublisher<WatchAXOutput, Never> in
                AnyPublisher.create { [weak self] observer in
                    self?.activateAccessibilities()

                    guard
                        let runningApplication = self,
                        let app = Application(runningApplication)
                    else { return AnyCancellable {} }

                    AXUIElementSetMessagingTimeout(app.element, 0.1)
                    let session = AXObservationSession<UIElement>()
                    let tracksFocusedWindow = elm == nil && validRoles.contains(.window)
                    func currentWindow() -> UIElement? {
                        guard tracksFocusedWindow else { return nil }
                        return try? app.attribute(.focusedWindow)
                    }

                    // AXSwift's Application.createObserver traps on some AX
                    // failures. Permission and process races must remain recoverable.
                    let callback: Observer.Callback = { [weak session] _, element, event in
                        let windowChanged = event == .focusedWindowChanged || event == .mainWindowChanged
                            || event == .windowCreated || event == .uiElementDestroyed
                        let canRecoverWindow = session?.hasWindow == false && event == .focusedUIElementChanged
                        if tracksFocusedWindow && (windowChanged || canRecoverWindow) {
                            var window = currentWindow()
                            // Floating panels may announce their creation before
                            // exposing AXFocusedWindow. Keep their destruction observable.
                            if window == nil && event == .windowCreated {
                                AXUIElementSetMessagingTimeout(element.element, 0.1)
                                if (try? element.role()) == .window { window = element }
                            }
                            session?.updateWindow(window)
                        }

                        observer.send((runningApplication, event))
                    }
                    guard let appObserver = try? Observer(
                        processID: runningApplication.processIdentifier, callback: callback
                    ) else { return AnyCancellable {} }

                    session.start(
                        registerApplication: { notify(appObserver, validRoles, elm ?? app, notifications) },
                        currentWindow: currentWindow,
                        registerWindow: { notify(appObserver, validRoles, $0, notifications) },
                        emitInitial: emitInitial,
                        emit: { observer.send((runningApplication, .focusedUIElementChanged)) }
                    )

                    return AnyCancellable {
                        session.cancel()
                        appObserver.stop()
                    }
                }
            }
            .eraseToAnyPublisher()
    }
}

extension NSRunningApplication {
    var ruleDisplayName: String {
        if NSApplication.isSpotlightApp(bundleIdentifier) {
            return "Spotlight"
        }

        return localizedName ?? bundleId() ?? description
    }

    func bundleId() -> String? {
        if let bundleIdentifier = bundleIdentifier {
            return bundleIdentifier
        }

        if let url = bundleURL ?? executableURL {
            return url.bundleId()
        }

        return nil
    }
}

extension NSRunningApplication {
    // For performance reasons Chromium only makes the webview accessible when there it detects voiceover through the `AXEnhancedUserInterface` attribute on the Chrome application itself:
    // http://dev.chromium.org/developers/design-documents/accessibility
    // Similarly, electron uses `AXManualAccessibility`:
    // https://electronjs.org/docs/tutorial/accessibility#assistive-technology
    func activateAccessibilities() {
        guard processIdentifier != ProcessInfo.processInfo.processIdentifier,
              bundleIdentifier?.starts(with: "com.apple.") != true else { return }

        activateAccessibility(attribute: "AXEnhancedUserInterface")
        activateAccessibility(attribute: "AXManualAccessibility")
    }

    func activateAccessibility(attribute: String) {
        if let application = Application(self) {
            AXUIElementSetMessagingTimeout(application.element, 0.1)
            guard let isSettable = try? application.attributeIsSettable(attribute),
                  isSettable else { return }
            if let rawValue: AnyObject = try? application.attribute(attribute),
               CFBooleanGetTypeID() == CFGetTypeID(rawValue),
               let enabled = rawValue as? Bool, enabled
            {
                return
            }

            try? application.setAttribute(attribute, value: true)
        }
    }
}
