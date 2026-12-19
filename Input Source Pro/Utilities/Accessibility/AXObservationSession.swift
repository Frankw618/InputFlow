import Combine
import Foundation

struct AXObservationRegistrationStatus {
    enum Scope { case application, window, discovery }

    let scope: Scope
    let isRegistered: Bool
    let needsRetry: Bool
    var gainedNotification = true
}

/// Sends one snapshot before registration work, then closes that observation gap
/// when the application first has usable notifications. Usable retries close
/// gaps where a notification was not yet registered. The
/// owner activates Accessibility before start().
final class AXObservationInitialRefresh {
    private enum RegistrationState { case unobserved, unavailable, partial, complete }

    private let emit: () -> Void
    private let earlySnapshot: Bool
    private var hasStarted = false
    private var hasRegistered = false
    private var applicationRegistrationState = RegistrationState.unobserved
    private var windowRegistrationState = RegistrationState.unobserved
    private var isCancelled = false

    init(
        earlySnapshot: Bool = true,
        emit: @escaping () -> Void
    ) {
        self.earlySnapshot = earlySnapshot
        self.emit = emit
    }

    func start() {
        guard !hasStarted, !isCancelled else { return }
        hasStarted = true
        if earlySnapshot { emit() }
    }

    func didFinishRegistration(_ succeeded: Bool) {
        didFinishRegistration(AXObservationRegistrationStatus(
            scope: .application, isRegistered: succeeded, needsRetry: !succeeded
        ))
    }

    func didFinishRegistration(_ status: AXObservationRegistrationStatus) {
        guard hasStarted, !isCancelled else { return }
        if status.scope == .discovery {
            if status.isRegistered { emit() }
            return
        }
        let state: RegistrationState = !status.isRegistered ? .unavailable
            : status.needsRetry ? .partial : .complete
        let previous = status.scope == .window ? windowRegistrationState : applicationRegistrationState
        // A partial retry can recover one notification while another fails.
        // The aggregate registration can still be partial after recovery.
        let recovered = status.isRegistered && (previous == .unavailable || previous == .partial)
        if status.scope == .window {
            windowRegistrationState = state
            // A fallback window may be the only usable subscription. Close its
            // initial gap here when no application registration can do so.
            let firstFallback = previous == .unobserved && status.isRegistered
                && applicationRegistrationState == .unavailable
            if (recovered && status.gainedNotification) || firstFallback { emit() }
            return
        }

        applicationRegistrationState = state
        if status.isRegistered {
            // Even a resolved early snapshot can change before subscription.
            // The first usable application registration closes that gap after
            // its initial window registration has also been attempted.
            let shouldRefresh = (recovered && status.gainedNotification) || !hasRegistered
            hasRegistered = true
            if shouldRefresh { emit() }
        }
    }

    func cancel() { isCancelled = true }
}

/// Keeps one application registration and one current-window registration.
/// The session owns cancellation of app, window and window-discovery retries.
final class AXObservationSession<Window: Equatable> {
    private let schedule: AXObservationRetry.Schedule
    private var applicationConnection: AXObservationRetry?
    private var windowConnection: AXObservationRetry?
    private var lastVerifiedWindow: Window?
    private var registeredWindow: Window?
    private let windowReplaced: () -> Void
    private var discovery: AXObservationRetry?
    private var currentWindow: (() throws -> Window?)?
    private var registerWindow: ((Window) throws -> AXObservationRegistration)?

    private var registrationDidFinish: ((AXObservationRegistrationStatus) -> Void)?

    var hasWindow: Bool { windowConnection?.isRegistered == true }

    init(schedule: @escaping AXObservationRetry.Schedule = AXObservationRetry.scheduleOnMain,
         windowReplaced: @escaping () -> Void = {}) {
        self.schedule = schedule
        self.windowReplaced = windowReplaced
    }

    func start(
        registerApplication: @escaping () throws -> AXObservationRegistration,
        currentWindow: @escaping () throws -> Window?,
        registerWindow: @escaping (Window) throws -> AXObservationRegistration,
        registrationDidFinish: @escaping (AXObservationRegistrationStatus) -> Void = { _ in }
    ) {
        cancel()
        self.registerWindow = registerWindow
        self.registrationDidFinish = registrationDidFinish
        self.currentWindow = currentWindow
        let connection = AXObservationRetry(schedule: schedule, completed: { [weak self] result in
            guard let self, self.registerWindow != nil else { return }
            if result.isRegistered { self.refreshWindow() }
            registrationDidFinish(.init(scope: .application, isRegistered: result.isRegistered,
                                        needsRetry: result.needsRetry, gainedNotification: result.gainedNotification))
        }, attempt: registerApplication)
        applicationConnection = connection
        connection.start()
        if !connection.isRegistered { refreshWindow() }
    }

    /// A confirmed nil detaches the old window. A transport failure does not.
    /// Recovery is independent of the app registration and any further callbacks.
    func refreshWindow(created: () -> Window? = { nil }) {
        guard let currentWindow else { return }
        do {
            let latest = try currentWindow()
            let recovering = discovery != nil
            discovery?.cancel()
            discovery = nil
            if let latest {
                updateWindow(latest)
            } else {
                // A newly-created background window can be watched, but only
                // a successful focused-window read can establish a transition.
                replaceRegistration(with: created())
            }
            if recovering { reportDiscovery(true) }
        } catch {
            guard AXObservationRegistration.isTransient(error), discovery == nil else { return }
            reportDiscovery(false)
            let retry = AXObservationRetry(schedule: schedule) { [weak self] in
                guard let self, let read = self.currentWindow else { return .unavailable }
                let recovered = try read()
                self.discovery = nil
                self.updateWindow(recovered)
                self.reportDiscovery(true)
                return .unavailable
            }
            discovery = retry
            retry.start(afterFailure: true)
        }
    }

    private func reportDiscovery(_ succeeded: Bool) {
        registrationDidFinish?(.init(scope: .discovery, isRegistered: succeeded, needsRetry: !succeeded))
    }

    func updateWindow(_ newWindow: Window?) {
        guard registerWindow != nil else { return }
        if let newWindow {
            let changed = lastVerifiedWindow.map { $0 != newWindow } ?? false
            lastVerifiedWindow = newWindow
            if changed { windowReplaced() }
            guard lastVerifiedWindow == newWindow else { return }
        }
        replaceRegistration(with: newWindow)
    }

    private func replaceRegistration(with newWindow: Window?) {
        guard let registerWindow, registeredWindow != newWindow else { return }
        windowConnection?.cancel()
        windowConnection = nil
        registeredWindow = newWindow
        if let newWindow {
            let connection = AXObservationRetry(schedule: schedule, completed: { [weak self] result in
                self?.registrationDidFinish?(.init(scope: .window, isRegistered: result.isRegistered,
                                                    needsRetry: result.needsRetry, gainedNotification: result.gainedNotification))
            }) { try registerWindow(newWindow) }
            windowConnection = connection
            connection.start()
        }
    }

    func cancel() {
        registrationDidFinish = nil
        currentWindow = nil
        discovery?.cancel()
        discovery = nil
        registerWindow = nil
        lastVerifiedWindow = nil
        registeredWindow = nil
        windowConnection?.cancel()
        windowConnection = nil
        applicationConnection?.cancel()
        applicationConnection = nil
    }

    deinit { cancel() }
}
