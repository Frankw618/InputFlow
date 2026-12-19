import Foundation
import os

/// Synchronizes disable/sleep/timeouts with the final signal syscall, without
/// holding a lock while querying another process or WindowServer.
final class CursorServiceOperationGate: @unchecked Sendable {
    struct Ticket: Equatable {
        let generation: UInt64
        let operation: UInt64
        let expiresAt: TimeInterval
    }

    struct Authorization: Equatable {
        let result: CursorServiceTerminationResult
        let attemptedAt: TimeInterval
    }

    struct Completion: Equatable {
        let authorization: Authorization?
    }

    struct Invalidation {
        let ticket: Ticket
        let completion: Completion
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var operation: UInt64 = 0
    private var mode: CursorServiceRecoveryPolicy.Mode = .off
    private var suspensions: Set<String> = []
    private var ticket: Ticket?
    private var authorization: Authorization?

    func setMode(_ value: CursorServiceRecoveryPolicy.Mode,
                 enqueue: (UInt64, Invalidation?) -> Void = { _, _ in }) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let interrupted = ticket.map { Invalidation(ticket: $0, completion: Completion(authorization: authorization)) }
        mode = value
        generation &+= 1
        ticket = nil
        enqueue(generation, interrupted)
        return generation
    }

    func setSuspended(_ value: Bool, reason: String,
                      enqueue: (UInt64, Bool, Invalidation?) -> Void = { _, _, _ in }) -> (generation: UInt64, suspended: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let interrupted = ticket.map { Invalidation(ticket: $0, completion: Completion(authorization: authorization)) }
        if value { suspensions.insert(reason) } else { suspensions.remove(reason) }
        generation &+= 1
        ticket = nil
        enqueue(generation, !suspensions.isEmpty, interrupted)
        return (generation, !suspensions.isEmpty)
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == expected
    }

    func begin(generation expected: UInt64, expiresAt: TimeInterval = .infinity) -> Ticket? {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expected, mode != .off, suspensions.isEmpty, ticket == nil else { return nil }
        operation &+= 1
        let next = Ticket(generation: generation, operation: operation, expiresAt: expiresAt)
        ticket = next
        authorization = nil
        return next
    }

    func authorize(_ expected: Ticket, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                   send: () -> CursorServiceTerminationResult) -> CursorServiceTerminationResult {
        lock.lock()
        defer { lock.unlock() }
        guard ticket == expected, generation == expected.generation,
              mode == .automatic, suspensions.isEmpty, authorization == nil,
              now < expected.expiresAt else { return .cancelled }
        let result = send()
        authorization = Authorization(result: result, attemptedAt: now)
        return result
    }

    /// Also invalidates a delayed worker. Returns nil for an already invalidated
    /// operation. A valid completion preserves the real syscall result, including
    /// a failure that must not be replaced with a generic timeout.
    func finish(_ expected: Ticket) -> Completion? {
        lock.lock()
        defer { lock.unlock() }
        guard ticket == expected, generation == expected.generation else { return nil }
        ticket = nil
        return Completion(authorization: authorization)
    }
}

struct CursorServiceMonitorSnapshot: Equatable {
    let status: CursorServiceRecoveryPolicy.Status
    let lastRecoveryAt: Date?
    let nextRetryAt: Date?

    init(status: CursorServiceRecoveryPolicy.Status, lastRecoveryAt: Date?, nextRetryAt: Date? = nil) {
        self.status = status
        self.lastRecoveryAt = lastRecoveryAt
        self.nextRetryAt = nextRetryAt
    }
}

protocol CursorServiceMonitoring: AnyObject, Sendable {
    func setMode(_ mode: CursorServiceRecoveryPolicy.Mode)
    func setSuspended(_ suspended: Bool, reason: String)
    func stop()
}

/// One control queue and at most one native operation in flight. A slow private
/// API can occupy its worker, but cannot block Settings, queue more probes, or
/// authorize a late signal after timeout, sleep, or disabling the feature.
final class CursorServiceMonitor: CursorServiceMonitoring, @unchecked Sendable {
    typealias AuthorizeSignal = (_ send: () -> CursorServiceTerminationResult) -> CursorServiceTerminationResult

    struct Dependencies {
        let observe: () -> CursorServiceObservation
        let terminate: (CursorServiceIdentity, AuthorizeSignal) -> CursorServiceTerminationResult
        let now: () -> TimeInterval
        let date: () -> Date

        static func live() -> Dependencies {
            let system = CursorServiceSystem()
            return Dependencies(
                observe: { system.observe() },
                terminate: { system.terminate($0, authorizeSignal: $1) },
                now: { ProcessInfo.processInfo.systemUptime },
                date: Date.init
            )
        }
    }

    private enum Operation {
        case observe
        case terminate(CursorServiceIdentity)

        var timeoutIssue: CursorServiceIssue {
            switch self {
            case .observe:
                return CursorServiceIssue(stage: .observeService, reason: .deadlineExceeded)
            case let .terminate(identity):
                return CursorServiceIssue(stage: .prepareRecovery, reason: .deadlineExceeded, pid: identity.pid)
            }
        }
    }

    private struct ActiveOperation {
        let ticket: CursorServiceOperationGate.Ticket
        let operation: Operation
        let startedAt: TimeInterval
        var settled = false
        var workerReturned = false
        var settlementResult: CursorServiceTerminationResult?
    }

    private let controlQueue = DispatchQueue(label: "com.frank.InputFlow.cursor-recovery.control", qos: .utility)
    private let workerQueue = DispatchQueue(label: "com.frank.InputFlow.cursor-recovery.probe", qos: .utility)
    private let gate = CursorServiceOperationGate()
    private let dependencies: Dependencies
    private let operationTimeout: TimeInterval
    private let delivery: LatestDelivery
    private let logger = Logger(subsystem: "com.frank.InputFlow", category: "CursorRecovery")
    private var policy: CursorServiceRecoveryPolicy
    private let scheduleAfter: (TimeInterval, DispatchWorkItem) -> Void
    private var poll: DispatchWorkItem?
    private var pollRevision: UInt64 = 0
    private var scheduledGeneration: UInt64 = 0
    private var expectedTickAt: TimeInterval?
    private var deadline: DispatchWorkItem?
    private var inFlight: ActiveOperation?
    private var lastRecoveryAt: Date?
    private var lastSnapshot: CursorServiceMonitorSnapshot?
    private var retryDeadline: TimeInterval?
    private var retryDate: Date?

    init(
        dependencies: Dependencies = .live(),
        operationTimeout: TimeInterval = 1,
        scheduleAfter: ((TimeInterval, DispatchWorkItem) -> Void)? = nil,
        deliver: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) },
        onUpdate: @escaping (CursorServiceMonitorSnapshot) -> Void
    ) {
        precondition(operationTimeout > 0)
        self.dependencies = dependencies
        self.operationTimeout = operationTimeout
        policy = CursorServiceRecoveryPolicy(now: dependencies.now())
        delivery = LatestDelivery(deliver: deliver, receive: onUpdate)
        self.scheduleAfter = scheduleAfter ?? { [controlQueue] delay, work in
            controlQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    deinit {
        deadline?.cancel()
        poll?.cancel()
    }

    func setMode(_ mode: CursorServiceRecoveryPolicy.Mode) {
        // Queue the transition under the same short lock as its generation.
        // Sleep notifications and UI changes can arrive on different threads.
        _ = gate.setMode(mode) { generation, interrupted in
            controlQueue.async { [weak self] in
                guard let self else { return }
                self.settleInvalidation(interrupted)
                let decision = self.policy.setMode(mode, now: self.dependencies.now())
                self.applyControl(decision, generation: generation)
            }
        }
    }

    func setSuspended(_ suspended: Bool, reason: String) {
        _ = gate.setSuspended(suspended, reason: reason) { generation, isSuspended, interrupted in
            controlQueue.async { [weak self] in
                guard let self else { return }
                self.settleInvalidation(interrupted)
                let now = self.dependencies.now()
                let decision = isSuspended ? self.policy.suspend(now: now) : self.policy.resume(now: now)
                self.applyControl(decision, generation: generation)
            }
        }
    }

    func stop() { setMode(.off) }

    private func settleInvalidation(_ interrupted: CursorServiceOperationGate.Invalidation?) {
        guard let interrupted, let active = inFlight,
              active.ticket == interrupted.ticket, !active.settled else { return }
        inFlight?.settled = true
        if case let .terminate(identity) = active.operation {
            _ = settleTermination(identity, completion: interrupted.completion, fallback: .cancelled)
        }
        if active.workerReturned { releaseWorker(active.ticket) }
    }

    private func applyControl(_ decision: CursorServiceRecoveryPolicy.Decision, generation: UInt64) {
        guard gate.isCurrent(generation) else { return }
        deadline?.cancel()
        deadline = nil
        publish(decision.status)
        schedule(decision.nextDelay, generation: generation)
    }

    private func schedule(_ delay: TimeInterval?, generation: UInt64) {
        guard gate.isCurrent(generation) else { return }
        scheduledGeneration = generation
        pollRevision &+= 1
        let revision = pollRevision
        poll?.cancel()
        poll = nil
        guard let delay else {
            expectedTickAt = nil
            return
        }
        expectedTickAt = dependencies.now() + delay
        let work = DispatchWorkItem { [weak self] in
            self?.controlQueue.async { [weak self] in
                guard let self, self.gate.isCurrent(generation), self.pollRevision == revision else { return }
                self.tick()
            }
        }
        poll = work
        scheduleAfter(delay, work)
    }

    private func tick() {
        let generation = scheduledGeneration
        guard gate.isCurrent(generation) else { return }
        let now = dependencies.now()
        // Do not treat a heavily delayed tick (including sleep) as another
        // consecutive hang confirmation. Workspace wake notifications provide
        // the usual path; this also covers delayed event delivery.
        if let expectedTickAt, now - expectedTickAt > 10 {
            _ = policy.suspend(now: now)
            let decision = policy.resume(now: now)
            applyControl(decision, generation: generation)
            return
        }
        if let active = inFlight {
            // Missing observations break continuity, but cannot turn an already
            // known syscall result into a new "no signal was sent" timeout.
            let issue = CursorServiceIssue(stage: .observeService, reason: .operationPending)
            _ = policy.consume(.unavailable(issue), now: now)
            let status: CursorServiceRecoveryPolicy.Status
            if now - active.startedAt >= 30 {
                status = .workerBlocked
            } else if case .sent? = active.settlementResult {
                status = .waitingForExit
            } else if case let .failed(failure)? = active.settlementResult, failure.requiresAttention {
                status = .needsAttention(failure)
            } else {
                status = .unavailable(issue)
            }
            publish(status)
            schedule(5, generation: generation)
            return
        }
        start(.observe, generation: generation)
    }

    @discardableResult
    private func start(_ operation: Operation, generation: UInt64) -> Bool {
        let now = dependencies.now()
        guard inFlight == nil,
              let ticket = gate.begin(generation: generation, expiresAt: now + operationTimeout)
        else { return false }
        inFlight = ActiveOperation(ticket: ticket, operation: operation, startedAt: now)
        let timeout = DispatchWorkItem { [weak self] in
            self?.controlQueue.async { [weak self] in self?.timedOut(ticket: ticket) }
        }
        deadline = timeout
        scheduleAfter(operationTimeout, timeout)
        workerQueue.async { [weak self] in
            guard let self else { return }
            switch operation {
            case .observe:
                let result = self.dependencies.observe()
                self.controlQueue.async { [weak self] in self?.observed(result, ticket: ticket) }
            case let .terminate(identity):
                let result = self.dependencies.terminate(identity) { send in
                    self.gate.authorize(ticket, now: self.dependencies.now(), send: send)
                }
                self.controlQueue.async { [weak self] in self?.terminated(identity, result: result, ticket: ticket) }
            }
        }
        return true
    }

    private func releaseWorker(_ ticket: CursorServiceOperationGate.Ticket) {
        guard let active = inFlight, active.ticket == ticket else { return }
        inFlight = nil
        deadline?.cancel()
        deadline = nil
        // Keep the current policy's planned poll when a discarded callback
        // returns. This does not publish its stale result or restart backoff.
        if active.settled, let expectedTickAt {
            schedule(max(0, expectedTickAt - dependencies.now()), generation: scheduledGeneration)
        }
    }

    private func observed(_ observation: CursorServiceObservation, ticket: CursorServiceOperationGate.Ticket) {
        guard inFlight?.ticket == ticket else { return }
        inFlight?.workerReturned = true
        if dependencies.now() >= ticket.expiresAt { timedOut(ticket: ticket) }
        if inFlight?.settled == true {
            releaseWorker(ticket)
            return
        }
        // A control change may have invalidated the gate synchronously while
        // its queue callback is still behind us. It owns this settlement; keep
        // the ticket until that callback has consumed the captured outcome.
        guard gate.finish(ticket) != nil else { return }
        releaseWorker(ticket)
        let decision = policy.consume(observation, now: dependencies.now())
        publish(decision.status)
        if let identity = decision.terminate {
            if !start(.terminate(identity), generation: ticket.generation) {
                let cancelled = policy.recordTerminationResult(for: identity, result: .cancelled, now: dependencies.now())
                publish(cancelled.status)
                schedule(cancelled.nextDelay, generation: scheduledGeneration)
            }
        } else {
            schedule(decision.nextDelay, generation: ticket.generation)
        }
    }

    private func terminated(_ identity: CursorServiceIdentity, result: CursorServiceTerminationResult,
                            ticket: CursorServiceOperationGate.Ticket) {
        guard inFlight?.ticket == ticket else { return }
        inFlight?.workerReturned = true
        if dependencies.now() >= ticket.expiresAt { timedOut(ticket: ticket) }
        if inFlight?.settled == true {
            releaseWorker(ticket)
            return
        }
        guard let completion = gate.finish(ticket) else { return }
        let decision = settleTermination(identity, completion: completion, fallback: result)
        releaseWorker(ticket)
        publish(decision.status)
        schedule(decision.nextDelay, generation: scheduledGeneration)
    }

    private func settleTermination(
        _ identity: CursorServiceIdentity,
        completion: CursorServiceOperationGate.Completion,
        fallback: CursorServiceTerminationResult
    ) -> CursorServiceRecoveryPolicy.Decision {
        let result = completion.authorization?.result ?? fallback
        inFlight?.settlementResult = result
        let signalTime = completion.authorization?.attemptedAt
        let decision = policy.recordTerminationResult(for: identity, result: result, now: dependencies.now(), signalTime: signalTime)
        // The policy uses the actual syscall time, even if a native callback was
        // delayed. Log settlement here, not only when that callback returns.
        switch result {
        case .sent:
            logger.notice("Cursor recovery signal sent pid=\(identity.pid) start=\(identity.startSeconds).\(identity.startMicroseconds) uptime=\(signalTime ?? self.dependencies.now())")
        case let .failed(issue), let .deferred(issue):
            logger.error("Cursor recovery not sent pid=\(identity.pid) start=\(identity.startSeconds).\(identity.startMicroseconds) issue=\(issue.diagnosticDescription, privacy: .public)")
        case .cancelled:
            logger.info("Cursor recovery cancelled pid=\(identity.pid), no signal sent")
        }
        return decision
    }

    private func timedOut(ticket: CursorServiceOperationGate.Ticket) {
        guard let active = inFlight, active.ticket == ticket, !active.settled,
              let completion = gate.finish(ticket) else { return }
        // Keep inFlight until the native worker actually returns. This caps the
        // number of workers at one even if a private system call never returns.
        inFlight?.settled = true
        deadline = nil
        let decision: CursorServiceRecoveryPolicy.Decision
        switch active.operation {
        case .observe:
            decision = policy.consume(.unavailable(active.operation.timeoutIssue), now: dependencies.now())
        case let .terminate(identity):
            decision = settleTermination(identity, completion: completion,
                                         fallback: .deferred(active.operation.timeoutIssue))
        }
        publish(decision.status)
        schedule(decision.nextDelay, generation: ticket.generation)
    }

    private func publish(_ status: CursorServiceRecoveryPolicy.Status) {
        if status == .recovered, lastSnapshot?.status != .recovered { lastRecoveryAt = dependencies.date() }
        let nextDeadline: TimeInterval?
        switch status {
        case let .retryScheduled(_, notBefore): nextDeadline = notBefore
        case let .rateLimited(until), let .cooldown(until): nextDeadline = until
        default: nextDeadline = nil
        }
        if nextDeadline != retryDeadline {
            retryDeadline = nextDeadline
            retryDate = nextDeadline.map { dependencies.date().addingTimeInterval(max(0, $0 - dependencies.now())) }
        }
        let snapshot = CursorServiceMonitorSnapshot(status: status, lastRecoveryAt: lastRecoveryAt, nextRetryAt: retryDate)
        guard snapshot != lastSnapshot else { return }
        lastSnapshot = snapshot
        switch status {
        case let .unavailable(issue):
            logger.notice("Cursor monitoring unavailable: \(issue.diagnosticDescription, privacy: .public)")
        case let .retryScheduled(issue, notBefore):
            logger.notice("Cursor recovery retry scheduled uptime=\(notBefore), issue=\(issue.diagnosticDescription, privacy: .public)")
        case let .rateLimited(until):
            logger.notice("Cursor recovery rate limited until uptime=\(until); monitoring continues")
        case let .needsAttention(issue):
            logger.error("Cursor recovery needs attention: \(issue.diagnosticDescription, privacy: .public)")
        case .originalDidNotExit:
            logger.error("Cursor original instance did not exit; monitoring continues without repeating its signal")
        case .workerBlocked:
            logger.error("Cursor native operation has not returned for 30 seconds; no additional worker is started")
        case .recovered: logger.notice("Cursor replacement confirmed responsive")
        default: break
        }
        delivery.send(snapshot)
    }

    /// A blocked UI retains only the newest update, never one main-queue task
    /// per poll. Normal healthy polling produces no UI updates at all.
    private final class LatestDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private let deliver: (@escaping () -> Void) -> Void
        private let receive: (CursorServiceMonitorSnapshot) -> Void
        private var pending: CursorServiceMonitorSnapshot?
        private var scheduled = false

        init(deliver: @escaping (@escaping () -> Void) -> Void,
             receive: @escaping (CursorServiceMonitorSnapshot) -> Void) {
            self.deliver = deliver
            self.receive = receive
        }

        func send(_ snapshot: CursorServiceMonitorSnapshot) {
            lock.lock()
            pending = snapshot
            let needsDelivery = !scheduled
            scheduled = true
            lock.unlock()
            if needsDelivery { deliver { [weak self] in self?.flush() } }
        }

        private func flush() {
            lock.lock()
            let snapshot = pending
            pending = nil
            scheduled = false
            lock.unlock()
            if let snapshot { receive(snapshot) }
        }
    }
}
