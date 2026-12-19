import Foundation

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

    func authorize(_ expected: Ticket, clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                   send: () -> CursorServiceTerminationResult) -> CursorServiceTerminationResult {
        lock.lock()
        defer { lock.unlock() }
        // Sampling before acquiring the lock can authorize an already expired ticket.
        let now = clock()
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
