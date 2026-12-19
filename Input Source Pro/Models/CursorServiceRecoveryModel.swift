import AppKit
import Combine
import CoreGraphics
import Darwin

@MainActor
final class CursorServiceRecoveryModel: ObservableObject {
    typealias Mode = CursorServiceRecoveryPolicy.Mode
    static let modeKey = "cursorServiceRecoveryMode"

    @Published private(set) var mode: Mode
    @Published private(set) var statusText: String
    @Published private(set) var detailText: String?
    @Published private(set) var nextRetryAt: Date?
    @Published private(set) var lastRecoveryAt: Date?

    private let defaults: UserDefaults
    private var monitor: CursorServiceMonitoring?
    private var sessionObservers: [NSObjectProtocol] = []

    init(
        defaults: UserDefaults = .standard,
        observeSession: Bool = true,
        makeMonitor: (@escaping (CursorServiceMonitorSnapshot) -> Void) -> CursorServiceMonitoring = {
            CursorServiceMonitor(onUpdate: $0)
        }
    ) {
        self.defaults = defaults
        let initialMode = defaults.string(forKey: Self.modeKey).flatMap(Mode.init(rawValue:)) ?? .off
        mode = initialMode
        statusText = Self.text(for: initialMode == .off ? .off : .warmingUp)
        monitor = makeMonitor { [weak self] snapshot in
            MainActor.assumeIsolated { self?.receive(snapshot) }
        }
        if observeSession { watchSession() }
        monitor?.setMode(mode)
    }

    isolated deinit {
        monitor?.stop()
        for observer in sessionObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    func setMode(_ value: Mode) {
        guard value != mode else { return }
        mode = value
        defaults.set(value.rawValue, forKey: Self.modeKey)
        statusText = Self.text(for: value == .off ? .off : .warmingUp)
        detailText = nil
        nextRetryAt = nil
        monitor?.setMode(value)
    }

    func stop() { monitor?.stop() }

    private func receive(_ snapshot: CursorServiceMonitorSnapshot) {
        let text = Self.text(for: snapshot.status)
        if text != statusText { statusText = text }
        let detail = Self.detail(for: snapshot.status)
        if detail != detailText { detailText = detail }
        if snapshot.nextRetryAt != nextRetryAt { nextRetryAt = snapshot.nextRetryAt }
        if let date = snapshot.lastRecoveryAt, date != lastRecoveryAt { lastRecoveryAt = date }
    }

    private func watchSession() {
        let center = NSWorkspace.shared.notificationCenter
        // A saved automatic mode may launch in an already inactive user
        // session, before any workspace transition notification is received.
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let active = session?[kCGSessionOnConsoleKey as String] as? Bool == true
            && session?[kCGSessionLoginDoneKey as String] as? Bool == true
        monitor?.setSuspended(!active, reason: "session")
        let events: [(Notification.Name, Bool, String)] = [
            (NSWorkspace.willSleepNotification, true, "sleep"),
            (NSWorkspace.didWakeNotification, false, "sleep"),
            (NSWorkspace.sessionDidResignActiveNotification, true, "session"),
            (NSWorkspace.sessionDidBecomeActiveNotification, false, "session"),
        ]
        for (name, suspended, reason) in events {
            // The handler only reaches the thread-safe runtime boundary. It
            // does not wait for the main queue before invalidating a signal.
            let runtime = monitor
            sessionObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { _ in
                runtime?.setSuspended(suspended, reason: reason)
            })
        }
    }

    private static func text(for status: CursorServiceRecoveryPolicy.Status) -> String {
        let key: String
        switch status {
        case .off: key = "Off"
        case .suspended: key = "Suspended"
        case .warmingUp: key = "Warming Up"
        case .monitoring: key = "Monitoring"
        case .healthy: key = "Healthy"
        case .absent: key = "Absent"
        case .unavailable: key = "Unavailable"
        case .suspected: key = "Suspected"
        case .wouldRecover: key = "Would Recover"
        case .waitingForExit: key = "Waiting Exit"
        case .waitingForReplacement: key = "Waiting Replacement"
        case .recovered: key = "Recovered"
        case .cooldown: key = "Cooldown"
        case .retryScheduled: key = "Retry Scheduled"
        case .rateLimited: key = "Rate Limited"
        case .needsAttention: key = "Needs Attention"
        case .originalDidNotExit: key = "Original Did Not Exit"
        case .workerBlocked: key = "Worker Blocked"
        }
        return ("Cursor Recovery Status " + key).i18n()
    }

    private static func detail(for status: CursorServiceRecoveryPolicy.Status) -> String? {
        switch status {
        case let .unavailable(issue), let .retryScheduled(issue, _), let .needsAttention(issue):
            return detail(for: issue)
        case .originalDidNotExit:
            return "Cursor Recovery Detail Original Did Not Exit".i18n()
        case .workerBlocked:
            return "Cursor Recovery Detail Worker Blocked".i18n()
        case .rateLimited:
            return "Cursor Recovery Detail Rate Limited".i18n()
        default:
            return nil
        }
    }

    private static func detail(for issue: CursorServiceIssue) -> String {
        let key: String
        switch issue.reason {
        case .processChanged: key = "Process Changed"
        case .invalidResponse: key = "Invalid Response"
        case .ambiguousTargets: key = "Ambiguous Targets"
        case .detectorUnavailable: key = "Detector Unavailable"
        case .processNotRegistered: key = "Process Not Registered"
        case .connectionUnavailable: key = "Connection Unavailable"
        case .operationPending: key = "Operation Pending"
        case .deadlineExceeded:
            switch issue.stage {
            case .observeService: key = "Observation Timed Out"
            case .prepareRecovery: key = "Preparation Timed Out"
            default: key = "Deadline Exceeded"
            }
        case .invalidUserContext: key = "Invalid User Context"
        case .systemError, .unexpectedFailure:
            switch issue.stage {
            case .observeService: key = "Observation Unavailable"
            case .prepareRecovery: key = "Preparation Failed"
            case .enumerateProcesses: key = "Enumeration Failed"
            case .inspectProcess: key = "Identity Unavailable"
            case .checkResponsiveness: key = "Responsiveness Unavailable"
            case .sendSignal:
                key = issue.code == EPERM || issue.code == EACCES ? "Signal Denied" : "Signal Failed"
            }
        }
        return ("Cursor Recovery Issue " + key).i18n()
    }
}
