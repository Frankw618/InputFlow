import AppKit
import AXSwift
import Combine

struct AXObservationRegistration {
    let token: AnyCancellable?
    let needsRetry: Bool

    var isRegistered: Bool { token != nil }

    static let unavailable = Self(token: nil, needsRetry: false)
    static let retry = Self(token: nil, needsRetry: true)

    static func connected(_ cancel: @escaping () -> Void = {}) -> Self {
        Self(token: AnyCancellable(cancel), needsRetry: false)
    }

    static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? AXError else { return true }
        return error != .notificationUnsupported && error != .illegalArgument && error != .notImplemented
    }

    func cancel() { token?.cancel() }
}

/// A failed AX connection gets a finite retry burst. A later real AX event may
/// request another burst; there is no permanent timer or synthetic focus loop.
final class AXObservationRetry {
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> AnyCancellable

    private let schedule: Schedule
    private let attempt: () throws -> AXObservationRegistration
    private let delays: [TimeInterval]
    private var nextDelay = 0
    private var scheduled: AnyCancellable?
    private var registration = AXObservationRegistration.unavailable
    private var generation: UInt = 0
    private var hasStarted = false
    private var isAttempting = false
    private var isCancelled = false

    var isRegistered: Bool { registration.isRegistered }

    init(
        delays: [TimeInterval] = [0.1, 0.3, 0.8],
        schedule: @escaping Schedule = AXObservationRetry.scheduleOnMain,
        attempt: @escaping () throws -> AXObservationRegistration
    ) {
        self.delays = delays
        self.schedule = schedule
        self.attempt = attempt
    }

    static func scheduleOnMain(after delay: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return AnyCancellable { work.cancel() }
    }

    func start() {
        guard !hasStarted, !isCancelled else { return }
        hasStarted = true
        runAttempt()
    }

    func retryAfterEvent() {
        guard hasStarted, !isCancelled, !isAttempting,
              registration.needsRetry, scheduled == nil else { return }
        nextDelay = 0
        runAttempt()
    }

    private func runAttempt() {
        guard !isCancelled else { return }
        generation &+= 1
        let attemptedGeneration = generation
        isAttempting = true
        scheduled?.cancel()
        scheduled = nil
        registration.cancel()
        registration = .unavailable

        let result: AXObservationRegistration
        do { result = try attempt() }
        catch { result = AXObservationRegistration(token: nil, needsRetry: AXObservationRegistration.isTransient(error)) }
        isAttempting = false
        guard !isCancelled, generation == attemptedGeneration else {
            result.cancel()
            return
        }
        registration = result
        guard result.needsRetry, nextDelay < delays.count else { return }
        let delay = delays[nextDelay]
        nextDelay += 1
        scheduled = schedule(delay) { [weak self] in
            guard let self, !self.isCancelled, self.generation == attemptedGeneration else { return }
            self.runAttempt()
        }
    }

    func cancel() {
        isCancelled = true
        generation &+= 1
        scheduled?.cancel()
        scheduled = nil
        registration.cancel()
        registration = .unavailable
    }

    deinit { cancel() }
}

/// Registers independently so one unsupported event cannot suppress the rest.
/// Cancellation owns only successful registrations, including partial batches.
enum AXNotificationRegistrations {
    static func register<Notification: Equatable>(
        _ notifications: [Notification],
        add: (Notification) throws -> Void,
        remove: @escaping (Notification) throws -> Void
    ) -> AXObservationRegistration {
        var registered: [Notification] = []
        var needsRetry = false
        for notification in notifications where !registered.contains(notification) {
            do {
                try add(notification)
                registered.append(notification)
            } catch {
                needsRetry = needsRetry || AXObservationRegistration.isTransient(error)
            }
        }
        let token = registered.isEmpty ? nil : AnyCancellable {
            for notification in registered { try? remove(notification) }
        }
        return AXObservationRegistration(token: token, needsRetry: needsRetry)
    }
}

/// Keeps one application registration and one current-window registration.
/// A transient missing window cancels stale callbacks without ending the session.
final class AXObservationSession<Window: Equatable> {
    private let schedule: AXObservationRetry.Schedule
    private var applicationConnection: AXObservationRetry?
    private var windowConnection: AXObservationRetry?
    private var window: Window?
    private var registerWindow: ((Window) throws -> AXObservationRegistration)?

    var hasWindow: Bool { windowConnection?.isRegistered == true }

    init(schedule: @escaping AXObservationRetry.Schedule = AXObservationRetry.scheduleOnMain) {
        self.schedule = schedule
    }

    func start(
        registerApplication: @escaping () throws -> AXObservationRegistration,
        currentWindow: @escaping () -> Window?,
        registerWindow: @escaping (Window) throws -> AXObservationRegistration,
        emitInitial: Bool,
        emit: @escaping () -> Void
    ) {
        cancel()
        self.registerWindow = registerWindow
        var didEmitInitial = false
        let connection = AXObservationRetry(schedule: schedule) { [weak self] in
            guard let self else { return .unavailable }
            let result = try registerApplication()
            if result.isRegistered {
                self.updateWindow(currentWindow())
                if emitInitial && !didEmitInitial {
                    didEmitInitial = true
                    emit()
                }
            }
            return result
        }
        applicationConnection = connection
        connection.start()
        if !connection.isRegistered { updateWindow(currentWindow()) }
    }

    func updateWindow(_ newWindow: Window?) {
        guard let registerWindow else { return }
        guard window != newWindow else {
            windowConnection?.retryAfterEvent()
            return
        }
        windowConnection?.cancel()
        windowConnection = nil
        window = newWindow
        if let newWindow {
            let connection = AXObservationRetry(schedule: schedule) { try registerWindow(newWindow) }
            windowConnection = connection
            connection.start()
        }
    }

    func retryFailedRegistrations() {
        applicationConnection?.retryAfterEvent()
        windowConnection?.retryAfterEvent()
    }

    func cancel() {
        registerWindow = nil
        window = nil
        windowConnection?.cancel()
        windowConnection = nil
        applicationConnection?.cancel()
        applicationConnection = nil
    }

    deinit { cancel() }
}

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
                    let connection = AXObservationRetry { [weak self] in
                        self?.activateAccessibilities()

                        guard
                            let runningApplication = self,
                            let app = Application(runningApplication)
                        else { return .unavailable }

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
                            session?.retryFailedRegistrations()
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
                        let appObserver = try Observer(
                            processID: runningApplication.processIdentifier, callback: callback
                        )

                        session.start(
                            registerApplication: { try notify(appObserver, validRoles, elm ?? app, notifications) },
                            currentWindow: currentWindow,
                            registerWindow: { try notify(appObserver, validRoles, $0, notifications) },
                            emitInitial: emitInitial,
                            emit: { observer.send((runningApplication, .focusedUIElementChanged)) }
                        )

                        return .connected {
                            session.cancel()
                            appObserver.stop()
                        }
                    }
                    connection.start()
                    return AnyCancellable { connection.cancel() }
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
