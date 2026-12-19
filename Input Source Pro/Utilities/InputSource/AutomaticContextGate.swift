import Combine
import Foundation

extension SourceReconciliationCore {
    /// Every context is evaluated immediately. Only an actual selection attempt
    /// starts the interval; a decision needing selection can defer its context.
    /// Pending contexts replace one another; they never enter a FIFO.
    @MainActor
    final class AutomaticContextGate<Context> {
        typealias Schedule = (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> AnyCancellable

        private let minimumInterval: TimeInterval
        private let now: () -> TimeInterval
        private let schedule: Schedule
        private let awaitingPage: () -> Bool
        private var waitingForPage = false
        private let beforeApplyingPending: () -> Void
        private let apply: (Context) -> Void
        private var lastSelectionAttempt: TimeInterval?
        private var pending: Context?
        private var scheduledWork: AnyCancellable?
        // Timer callbacks and logical edits have separate lifetimes. Rearming
        // a timer must never refresh authority lost to an edit or a user choice.
        private var generation: UInt = 0
        private(set) var revision: UInt = 0
        private var isCancelled = false

        var hasPendingContext: Bool { pending != nil }

        init(
            minimumInterval: TimeInterval = 0.12,
            now: @escaping () -> TimeInterval,
            schedule: @escaping Schedule,
            awaitingPage: @escaping () -> Bool = { false },
            beforeApplyingPending: @escaping () -> Void = {},
            apply: @escaping (Context) -> Void
        ) {
            precondition(minimumInterval > 0)
            self.minimumInterval = minimumInterval
            self.now = now
            self.schedule = schedule
            self.awaitingPage = awaitingPage
            self.beforeApplyingPending = beforeApplyingPending
            self.apply = apply
        }

        func submit(_ context: Context) {
            guard !isCancelled else { return }
            invalidate()
            apply(context)
        }

        /// Call only after resolving a target different from the actual source.
        /// Returning true means the caller must publish the observed context
        /// without selecting or remembering its outgoing source as a choice.
        func deferSelectionIfNeeded(_ context: Context, externalChangeDuringEvaluation: Bool = false) -> Bool {
            guard !isCancelled else { return true }
            let time = now()
            let remaining = lastSelectionAttempt.map { ($0 + minimumInterval) - time } ?? 0
            guard remaining > 0 || awaitingPage() else { return false }
            if externalChangeDuringEvaluation {
                // A fresh source change takes precedence over automatic work
                // in the current burst, even before its notification arrives.
                cancelPending()
                return true
            }

            pending = context
            if scheduledWork == nil {
                if remaining > 0 { schedulePending(after: remaining) }
                else { waitingForPage = true }
            }
            return true
        }

        /// Focus checks and the single busy retry share the normal pending slot.
        /// The reducer owns their budget and deadline. Never displace newer work.
        @discardableResult
        func scheduleIfIdle(_ context: Context, after delay: TimeInterval) -> Bool {
            guard !isCancelled, pending == nil else { return false }
            pending = context
            schedulePending(after: delay)
            return true
        }

        private func schedulePending(after remaining: TimeInterval) {
            generation &+= 1
            let scheduledGeneration = generation
            scheduledWork = schedule(remaining) { [weak self] in
                self?.applyPending(generation: scheduledGeneration)
            }
        }

        /// Called at the system-selection boundary, after its fresh no-op check.
        func recordSelectionAttempt() {
            guard !isCancelled else { return }
            cancelPending()
            lastSelectionAttempt = now()
        }

        func pageVerified() {
            guard waitingForPage, !awaitingPage() else { return }
            waitingForPage = false
            applyPending(generation: generation)
        }

        func cancelPending() {
            waitingForPage = false
            generation &+= 1
            pending = nil
            scheduledWork?.cancel()
            scheduledWork = nil
        }

        func invalidate() {
            revision &+= 1
            cancelPending()
        }

        func cancel() {
            isCancelled = true
            invalidate()
        }

        private func applyPending(generation scheduledGeneration: UInt) {
            guard !isCancelled, generation == scheduledGeneration, pending != nil else { return }
            if awaitingPage() {
                scheduledWork = nil
                waitingForPage = true
                return
            }
            // Sample the actual source before retiring pending work. A source
            // change can cancel it even when its TIS notification arrives late.
            beforeApplyingPending()
            guard !isCancelled, generation == scheduledGeneration, let context = pending else { return }
            cancelPending()
            apply(context)
        }

        isolated deinit { scheduledWork?.cancel() }
    }
}
