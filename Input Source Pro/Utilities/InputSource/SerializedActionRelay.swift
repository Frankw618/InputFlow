import Combine
import Foundation

extension SourceReconciliationCore {
    /// Serializes synchronous Combine effects through the complete downstream
    /// scan/dedup/Published assignment. Nested sends are FIFO admissions; no
    /// downstream callback occurs before the current subject.send returns.
    ///
    /// Safety contract: bounded admissions and per-drain deliveries. Reaching
    /// either limit enters a STICKY TERMINAL FAULT, rejecting further sends.
    /// Previously delivered effects are NOT rolled back; queued events after
    /// fault are NOT delivered. The onFault callback fires once after safe
    /// cleanup. No claim of durable, lossless delivery under fault/cancellation.
    /// A downstream subscriber which never returns cannot be preempted.
    @MainActor
    final class SerializedActionRelay<Event> {
        struct Limits {
            let maxQueued: Int
            let maxDeliveriesPerDrain: Int
            init(maxQueued: Int = 64, maxDeliveriesPerDrain: Int = 256) {
                precondition(maxQueued > 0 && maxDeliveriesPerDrain > 0)
                self.maxQueued = maxQueued
                self.maxDeliveriesPerDrain = maxDeliveriesPerDrain
            }
        }

        enum Fault: Equatable {
            case queuedLimit(Int)
            case deliveryLimit(Int)
        }

        enum Admission: Equatable {
            case accepted // admission, NOT a guarantee of effect completion
            case fault(Fault)
        }

        private let subject = PassthroughSubject<Event, Never>()
        private let limits: Limits
        private let onFault: @MainActor (Fault) -> Void
        private var pending: [Event] = []
        private var head = 0
        private var isDelivering = false
        private(set) var terminalFault: Fault?

        init(limits: Limits = Limits(), onFault: @escaping @MainActor (Fault) -> Void) {
            self.limits = limits
            self.onFault = onFault
        }

        var publisher: AnyPublisher<Event, Never> {
            subject.eraseToAnyPublisher()
        }

        @discardableResult
        func send(_ event: Event) -> Admission {
            if let fault = terminalFault { return .fault(fault) }
            // The processed prefix is not live backlog. Overflow must be a
            // visible terminal fault, not an unreported silent drop.
            if pending.count - head >= limits.maxQueued {
                let fault = Fault.queuedLimit(limits.maxQueued)
                terminalFault = fault
                return .fault(fault)
            }
            pending.append(event)
            guard !isDelivering else { return .accepted }
            drain()
            return terminalFault.map { .fault($0) } ?? .accepted
        }

        private func drain() {
            precondition(!isDelivering)
            isDelivering = true
            var deliveries = 0
            // Always finish retiring accepted payloads, including those admitted
            // by finalizers while previous storage is being destroyed. A fault
            // disables deliveries in the inner guard, NOT cleanup of new pending.
            while true {
                while head < pending.count && terminalFault == nil {
                    if deliveries >= limits.maxDeliveriesPerDrain {
                        terminalFault = .deliveryLimit(limits.maxDeliveriesPerDrain)
                        break
                    }
                    let next = pending[head]
                    head += 1
                    deliveries += 1
                    subject.send(next)
                }
                // A fault may also arise INSIDE retireStorage() via a finalizer.
                // Keep iterating until no accepted payload remains, even then.
                retireStorage()
                if pending.isEmpty { break }
            }
            isDelivering = false
            if let fault = terminalFault { onFault(fault) }
        }

        private func retireStorage() {
            // Copy/move the old buffer into a LOCAL holder before resetting
            // active storage. Payload deinit may synchronously call send();
            // that callback appends only to the NEW pending array, not the
            // array being mutated/released below. Keep isDelivering true.
            var retired = pending
            pending = []
            head = 0
            retired.removeAll(keepingCapacity: false)
            // All deinit-enqueued events are inspected by the enclosing drain.
        }
    }
}
