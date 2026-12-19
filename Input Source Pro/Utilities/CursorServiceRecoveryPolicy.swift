import Foundation

struct CursorServiceIdentity: Equatable, Sendable {
    let pid: Int32
    let uid: UInt32
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let executablePath: String
}

struct CursorServiceIssue: Error, Equatable, Sendable, LocalizedError {
    enum Stage: String, Sendable {
        case enumerateProcesses, inspectProcess, checkResponsiveness, sendSignal
        case observeService, prepareRecovery
    }

    enum Reason: String, Sendable {
        case systemError, processChanged, invalidResponse, ambiguousTargets
        case detectorUnavailable, processNotRegistered, connectionUnavailable
        case deadlineExceeded, operationPending, invalidUserContext, unexpectedFailure
    }

    let stage: Stage
    let reason: Reason
    let code: Int32?
    let pid: Int32?

    init(stage: Stage, reason: Reason, code: Int32? = nil, pid: Int32? = nil) {
        self.stage = stage
        self.reason = reason
        self.code = code
        self.pid = pid
    }

    var diagnosticDescription: String {
        var value = "\(stage.rawValue).\(reason.rawValue)"
        if let code { value += " code=\(code)" }
        if let pid { value += " pid=\(pid)" }
        return value
    }

    var errorDescription: String? { diagnosticDescription }

    var requiresAttention: Bool {
        stage == .sendSignal || reason == .detectorUnavailable || reason == .invalidUserContext
    }
}

enum CursorServiceObservation: Equatable, Sendable {
    case healthy(CursorServiceIdentity)
    case unresponsive(CursorServiceIdentity)
    case absent
    case unavailable(CursorServiceIssue)
}

enum CursorServiceTerminationResult: Equatable, Sendable {
    case sent
    case cancelled
    case deferred(CursorServiceIssue)
    case failed(CursorServiceIssue)
}

/// Pure policy. Observations continue while automatic actions wait or require
/// attention. Only Off and session suspension stop the monitoring schedule.
struct CursorServiceRecoveryPolicy: Sendable {
    enum Mode: String, Equatable, Sendable {
        case off, observe, automatic
    }

    enum Status: Equatable, Sendable {
        case off
        case suspended
        case warmingUp
        case monitoring
        case healthy
        case absent
        case unavailable(CursorServiceIssue)
        case suspected(count: Int)
        case wouldRecover
        case waitingForExit
        case waitingForReplacement
        case recovered
        case cooldown(until: TimeInterval)
        case retryScheduled(issue: CursorServiceIssue, notBefore: TimeInterval)
        case rateLimited(until: TimeInterval)
        case needsAttention(CursorServiceIssue)
        case originalDidNotExit
        case workerBlocked
    }

    struct Decision: Equatable, Sendable {
        let status: Status
        let nextDelay: TimeInterval?
        let terminate: CursorServiceIdentity?
    }

    private struct Suspicion: Sendable {
        let identity: CursorServiceIdentity
        let firstObservedAt: TimeInterval
        var count: Int
    }

    private struct HealthyRun: Sendable {
        let identity: CursorServiceIdentity
        let firstObservedAt: TimeInterval
        var lastObservedAt: TimeInterval
    }

    private struct Retry: Sendable {
        let issue: CursorServiceIssue
        let notBefore: TimeInterval
    }

    private struct Attention: Sendable {
        let issue: CursorServiceIssue
        let identity: CursorServiceIdentity?
    }

    private struct Recovery: Sendable {
        let original: CursorServiceIdentity
        var originalExitDeadline: TimeInterval?
        var originalWasAbsent = false
        var unresponsiveReplacement: CursorServiceIdentity?
        var replacementDeadline: TimeInterval?

        mutating func resetDeadlines() {
            originalExitDeadline = nil
            unresponsiveReplacement = nil
            replacementDeadline = nil
        }
    }

    private static let normalDelay: TimeInterval = 5
    private static let abnormalDelay: TimeInterval = 2
    private static let gracePeriod: TimeInterval = 15
    private static let confirmationDuration: TimeInterval = 4
    private static let recoveryTimeout: TimeInterval = 30
    private static let healthyResetDuration: TimeInterval = 30
    private static let cooldownDuration: TimeInterval = 60
    private static let attemptWindow: TimeInterval = 10 * 60
    private static let maximumAttempts = 3
    private static let retryDelays: [TimeInterval] = [5, 15, 60]

    private(set) var mode: Mode
    private(set) var status: Status
    private var isSuspended = false
    private var graceUntil: TimeInterval?
    private var suspicion: Suspicion?
    private var healthyRun: HealthyRun?
    private var pendingTermination: CursorServiceIdentity?
    private var recovery: Recovery?
    private var attempts: [TimeInterval] = []
    private var lastAttemptAt: TimeInterval?
    private var lastSignalledIdentity: CursorServiceIdentity?
    private var retry: Retry?
    private var consecutivePreflightFailures = 0
    private var attention: Attention?

    init(mode: Mode = .off, now: TimeInterval) {
        self.mode = mode
        status = mode == .off ? .off : .warmingUp
        graceUntil = mode == .off ? nil : now + Self.gracePeriod
    }

    /// Mode changes cannot refill the signal budget or erase a sent instance.
    /// An explicit Off -> enabled transition permits retrying a signal error,
    /// but transient-failure backoff retains its original deadline and count.
    mutating func setMode(_ newMode: Mode, now: TimeInterval) -> Decision {
        guard newMode != mode else { return currentDecision(now: now) }
        let wasOff = mode == .off
        mode = newMode
        suspicion = nil
        healthyRun = nil
        if newMode == .off {
            pendingTermination = nil
            recovery?.resetDeadlines()
            graceUntil = nil
        } else if wasOff {
            attention = nil
            recovery?.resetDeadlines()
            graceUntil = now + Self.gracePeriod
        }
        return currentDecision(now: now)
    }

    mutating func suspend(now: TimeInterval) -> Decision {
        isSuspended = true
        suspicion = nil
        healthyRun = nil
        graceUntil = nil
        recovery?.resetDeadlines()
        return currentDecision(now: now)
    }

    mutating func resume(now: TimeInterval) -> Decision {
        guard isSuspended else { return currentDecision(now: now) }
        isSuspended = false
        suspicion = nil
        healthyRun = nil
        recovery?.resetDeadlines()
        if mode != .off { graceUntil = now + Self.gracePeriod }
        return currentDecision(now: now)
    }

    mutating func consume(_ observation: CursorServiceObservation, now: TimeInterval) -> Decision {
        if let blocked = lifecycleDecision(now: now) { return blocked }
        updateHealthyRun(observation, now: now)
        clearResolvedAttention(observation)
        if pendingTermination != nil {
            return decision(.waitingForExit, delay: Self.abnormalDelay)
        }
        if recovery != nil { return consumeRecovery(observation, now: now) }

        switch observation {
        case .healthy:
            suspicion = nil
            return decision(.healthy, delay: Self.normalDelay)
        case .absent:
            suspicion = nil
            return decision(.absent, delay: Self.normalDelay)
        case let .unavailable(issue):
            return unavailable(issue)
        case let .unresponsive(identity):
            return considerTermination(identity, now: now)
        }
    }

    /// The runtime settles each operation ticket once, using the syscall's
    /// actual time for successful signals even if its callback arrives later.
    mutating func recordTerminationResult(
        for identity: CursorServiceIdentity,
        result: CursorServiceTerminationResult,
        now: TimeInterval,
        signalTime: TimeInterval? = nil
    ) -> Decision {
        guard pendingTermination == identity else { return currentDecision(now: now) }
        pendingTermination = nil
        suspicion = nil
        switch result {
        case .cancelled:
            break
        case let .deferred(issue), let .failed(issue):
            if issue.requiresAttention {
                attention = Attention(issue: issue, identity: identity)
            } else {
                consecutivePreflightFailures = min(Self.retryDelays.count, consecutivePreflightFailures + 1)
                retry = Retry(issue: issue, notBefore: now + Self.retryDelays[consecutivePreflightFailures - 1])
            }
        case .sent:
            let sentAt = signalTime ?? now
            attempts.append(sentAt)
            attempts.removeAll { now - $0 >= Self.attemptWindow }
            lastAttemptAt = sentAt
            lastSignalledIdentity = identity
            consecutivePreflightFailures = 0
            retry = nil
            attention = nil
            healthyRun = nil
            let inGrace = graceUntil.map { now < $0 } ?? false
            recovery = Recovery(
                original: identity,
                originalExitDeadline: isSuspended || inGrace || mode == .off ? nil : sentAt + Self.recoveryTimeout
            )
        }
        return currentDecision(now: now)
    }

    private mutating func consumeRecovery(
        _ observation: CursorServiceObservation,
        now: TimeInterval
    ) -> Decision {
        guard var active = recovery else { return currentDecision(now: now) }
        switch observation {
        case .absent:
            suspicion = nil
            active.originalWasAbsent = true
            active.resetDeadlines()
            recovery = active
            return decision(.waitingForReplacement, delay: Self.normalDelay)
        case let .unavailable(issue):
            active.unresponsiveReplacement = nil
            active.replacementDeadline = nil
            recovery = active
            return unavailable(issue)
        case let .healthy(identity), let .unresponsive(identity):
            if identity == active.original {
                suspicion = nil
                if active.originalExitDeadline == nil {
                    active.originalExitDeadline = now + Self.recoveryTimeout
                }
                active.originalWasAbsent = false
                active.unresponsiveReplacement = nil
                active.replacementDeadline = nil
                recovery = active
                if case .healthy = observation {
                    // A responsive original is usable, but it is not evidence
                    // that the requested process replacement completed.
                    return decision(.healthy, delay: Self.normalDelay)
                }
                if let deadline = active.originalExitDeadline, now >= deadline {
                    return decision(.originalDidNotExit, delay: Self.normalDelay)
                }
                return decision(.waitingForExit, delay: Self.abnormalDelay)
            }

            active.originalWasAbsent = true
            active.originalExitDeadline = nil
            if case .healthy = observation {
                suspicion = nil
                recovery = nil
                return decision(.recovered, delay: Self.normalDelay)
            }
            if active.unresponsiveReplacement != identity {
                suspicion = nil
                active.unresponsiveReplacement = identity
                active.replacementDeadline = now + Self.recoveryTimeout
            }
            recovery = active
            guard let deadline = active.replacementDeadline, now >= deadline else {
                suspicion = nil
                return decision(.waitingForReplacement, delay: Self.abnormalDelay)
            }
            return considerTermination(identity, now: now)
        }
    }

    private mutating func considerTermination(_ identity: CursorServiceIdentity, now: TimeInterval) -> Decision {
        if identity == lastSignalledIdentity {
            suspicion = nil
            return decision(.originalDidNotExit, delay: Self.normalDelay)
        }
        if let attention {
            suspicion = nil
            return decision(.needsAttention(attention.issue), delay: Self.normalDelay)
        }
        if mode == .automatic, let blocked = automaticWait(now: now) { return blocked }
        if var current = suspicion, current.identity == identity {
            current.count = min(3, current.count + 1)
            suspicion = current
        } else {
            suspicion = Suspicion(identity: identity, firstObservedAt: now, count: 1)
        }
        guard let suspicion, suspicion.count >= 3,
              now - suspicion.firstObservedAt >= Self.confirmationDuration else {
            return decision(.suspected(count: suspicion?.count ?? 1), delay: Self.abnormalDelay)
        }
        guard mode == .automatic else {
            return decision(.wouldRecover, delay: Self.abnormalDelay)
        }
        self.suspicion = nil
        pendingTermination = identity
        return decision(.waitingForExit, delay: Self.abnormalDelay, terminate: identity)
    }

    private mutating func unavailable(_ issue: CursorServiceIssue) -> Decision {
        suspicion = nil
        if issue.requiresAttention {
            // A read failure must not overwrite a signal error that still needs
            // an explicit retry or a different target instance.
            if attention?.issue.stage != .sendSignal {
                attention = Attention(issue: issue, identity: nil)
            }
            return decision(.needsAttention(issue), delay: Self.normalDelay)
        }
        return decision(.unavailable(issue), delay: Self.normalDelay)
    }

    private mutating func clearResolvedAttention(_ observation: CursorServiceObservation) {
        guard let attention else { return }
        let identity: CursorServiceIdentity
        switch observation {
        case let .healthy(value), let .unresponsive(value): identity = value
        case .absent, .unavailable: return
        }
        if attention.issue.stage != .sendSignal || attention.identity != identity {
            self.attention = nil
            suspicion = nil
        }
    }

    private mutating func updateHealthyRun(_ observation: CursorServiceObservation, now: TimeInterval) {
        guard case let .healthy(identity) = observation else {
            healthyRun = nil
            return
        }
        if var run = healthyRun, run.identity == identity,
           now >= run.lastObservedAt, now - run.lastObservedAt <= 2 * Self.normalDelay {
            run.lastObservedAt = now
            healthyRun = run
            if now - run.firstObservedAt >= Self.healthyResetDuration {
                consecutivePreflightFailures = 0
                retry = nil
            }
        } else {
            healthyRun = HealthyRun(identity: identity, firstObservedAt: now, lastObservedAt: now)
        }
    }

    /// Expiration only removes the barrier. Confirmations are not collected
    /// while waiting, so each retry begins with fresh observations afterward.
    private mutating func automaticWait(now: TimeInterval) -> Decision? {
        attempts.removeAll { now - $0 >= Self.attemptWindow }
        if let retry, now >= retry.notBefore { self.retry = nil }
        var until: TimeInterval?
        var waiting: Status?
        if let retry {
            until = retry.notBefore
            waiting = .retryScheduled(issue: retry.issue, notBefore: retry.notBefore)
        }
        if let lastAttemptAt, now < lastAttemptAt + Self.cooldownDuration,
           until == nil || lastAttemptAt + Self.cooldownDuration > until! {
            until = lastAttemptAt + Self.cooldownDuration
            waiting = .cooldown(until: lastAttemptAt + Self.cooldownDuration)
        }
        if attempts.count >= Self.maximumAttempts, let first = attempts.first,
           until == nil || first + Self.attemptWindow >= until! {
            until = first + Self.attemptWindow
            waiting = .rateLimited(until: first + Self.attemptWindow)
        }
        guard let waiting, let until else { return nil }
        suspicion = nil
        return decision(waiting, delay: min(Self.normalDelay, until - now))
    }

    private mutating func lifecycleDecision(now: TimeInterval) -> Decision? {
        if mode == .off { return decision(.off, delay: nil) }
        if isSuspended { return decision(.suspended, delay: nil) }
        if let graceUntil, now < graceUntil {
            suspicion = nil
            healthyRun = nil
            return decision(.warmingUp, delay: min(Self.normalDelay, graceUntil - now))
        }
        graceUntil = nil
        return nil
    }

    private mutating func currentDecision(now: TimeInterval) -> Decision {
        if let blocked = lifecycleDecision(now: now) { return blocked }
        if pendingTermination != nil { return decision(.waitingForExit, delay: Self.abnormalDelay) }
        if let attention { return decision(.needsAttention(attention.issue), delay: Self.normalDelay) }
        if let recovery {
            if mode == .automatic, retry != nil, let blocked = automaticWait(now: now) { return blocked }
            return decision(recovery.originalWasAbsent ? .waitingForReplacement : .waitingForExit,
                            delay: Self.abnormalDelay)
        }
        if mode == .automatic, let blocked = automaticWait(now: now) { return blocked }
        if let suspicion {
            if mode == .observe, suspicion.count >= 3,
               now - suspicion.firstObservedAt >= Self.confirmationDuration {
                return decision(.wouldRecover, delay: Self.abnormalDelay)
            }
            return decision(.suspected(count: suspicion.count), delay: Self.abnormalDelay)
        }
        return decision(.monitoring, delay: Self.normalDelay)
    }

    private mutating func decision(
        _ status: Status,
        delay: TimeInterval?,
        terminate: CursorServiceIdentity? = nil
    ) -> Decision {
        self.status = status
        return Decision(status: status, nextDelay: delay, terminate: terminate)
    }
}
