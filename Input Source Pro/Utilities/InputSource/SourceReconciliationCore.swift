import Combine
import Foundation

/// Shared reconciliation implementation, exercised with immutable test values
/// by the isolated XCTest target as well as by the running application.
/// No AppKit, TIS, preference store or timer is ever created here.
@MainActor
enum SourceReconciliationCore {
    struct Snapshot<Context, Source, Reason> {
        let appKind: Context?
        let inputSource: Source
        let inputSourceChangeReason: Reason
        /// The last actual sample is independent of an accepted request shown
        /// optimistically in inputSource. Repeated samples are not user choices.
        let actualSource: Source
        let pendingSelection: SelectionIntent<Context, Source>?
        let pendingCorrection: LateCompletionCorrection<Context, Source>?

        init(
            appKind: Context?, inputSource: Source, inputSourceChangeReason: Reason,
            actualSource: Source? = nil, pendingSelection: SelectionIntent<Context, Source>? = nil,
            pendingCorrection: LateCompletionCorrection<Context, Source>? = nil
        ) {
            self.appKind = appKind
            self.inputSource = inputSource
            self.inputSourceChangeReason = inputSourceChangeReason
            self.actualSource = actualSource ?? inputSource
            self.pendingSelection = pendingSelection
            self.pendingCorrection = pendingCorrection
        }
    }

    struct SelectionIntent<Context, Source> {
        let context: Context
        let requestedSource: Source
        let baselineSource: Source
        let expiresAt: TimeInterval
        let allowsLateCorrection: Bool

        init(context: Context, requestedSource: Source, baselineSource: Source,
             expiresAt: TimeInterval, allowsLateCorrection: Bool = true) {
            self.context = context
            self.requestedSource = requestedSource
            self.baselineSource = baselineSource
            self.expiresAt = expiresAt
            self.allowsLateCorrection = allowsLateCorrection
        }
    }

    /// Immutable identity is the revocable authorization for one corrective
    /// attempt. Keep it in the scan accumulator, not the deduplicated UI state.
    final class LateCompletionCorrection<Context, Source> {
        let context: Context
        let expectedActualSource: Source
        let expiresAt: TimeInterval

        init(context: Context, expectedActualSource: Source, expiresAt: TimeInterval) {
            self.context = context
            self.expectedActualSource = expectedActualSource
            self.expiresAt = expiresAt
        }

        func allowsSelection(actual: Source, at time: TimeInterval) -> Bool where Source: Equatable {
            time < expiresAt && actual == expectedActualSource
        }
    }

    enum Action<Context, Source> {
        case start
        case appChanged(Context)
        case contextObserved(Context?)
        case inputSourceChanged(Source)
        case correctLateSelection(LateCompletionCorrection<Context, Source>)
    }

    /// Every context is evaluated immediately. Only an actual selection attempt
    /// starts the interval; a decision needing selection can defer its context.
    /// Pending contexts replace one another; they never enter a FIFO.
    @MainActor
    final class AutomaticContextGate<Context> {
        typealias Schedule = (TimeInterval, @escaping @MainActor () -> Void) -> AnyCancellable

        private let minimumInterval: TimeInterval
        private let now: () -> TimeInterval
        private let schedule: Schedule
        private let beforeApplyingPending: () -> Void
        private let apply: (Context) -> Void
        private var lastSelectionAttempt: TimeInterval?
        private var pending: Context?
        private var scheduledWork: AnyCancellable?
        private var generation: UInt = 0
        private var isCancelled = false

        var hasPendingContext: Bool { pending != nil }

        init(
            minimumInterval: TimeInterval = 0.12,
            now: @escaping () -> TimeInterval,
            schedule: @escaping Schedule,
            beforeApplyingPending: @escaping () -> Void = {},
            apply: @escaping (Context) -> Void
        ) {
            precondition(minimumInterval > 0)
            self.minimumInterval = minimumInterval
            self.now = now
            self.schedule = schedule
            self.beforeApplyingPending = beforeApplyingPending
            self.apply = apply
        }

        func submit(_ context: Context) {
            guard !isCancelled else { return }
            apply(context)
        }

        /// Call only after resolving a target different from the actual source.
        /// Returning true means the caller must publish the observed context
        /// without selecting or remembering its outgoing source as a choice.
        func deferSelectionIfNeeded(_ context: Context, externalChangeDuringEvaluation: Bool = false) -> Bool {
            guard !isCancelled else { return true }
            let time = now()
            let remaining = lastSelectionAttempt.map { minimumInterval - (time - $0) } ?? 0
            guard remaining > 0 else { return false }
            if externalChangeDuringEvaluation {
                // A fresh source change takes precedence over automatic work
                // in the current burst, even before its notification arrives.
                cancelPending()
                return true
            }

            pending = context
            guard scheduledWork == nil else { return true }
            generation &+= 1
            let scheduledGeneration = generation
            scheduledWork = schedule(remaining) { [weak self] in
                self?.applyPending(generation: scheduledGeneration)
            }
            return true
        }

        /// Called at the system-selection boundary, after its fresh no-op check.
        func recordSelectionAttempt() {
            guard !isCancelled else { return }
            cancelPending()
            lastSelectionAttempt = now()
        }

        func cancelPending() {
            generation &+= 1
            pending = nil
            scheduledWork?.cancel()
            scheduledWork = nil
        }

        func cancel() {
            isCancelled = true
            cancelPending()
        }

        private func applyPending(generation scheduledGeneration: UInt) {
            guard !isCancelled, generation == scheduledGeneration, pending != nil else { return }
            // Sample the actual source before retiring pending work. A source
            // change can cancel it even when its TIS notification arrives late.
            beforeApplyingPending()
            guard !isCancelled, generation == scheduledGeneration, let context = pending else { return }
            pending = nil
            scheduledWork = nil
            apply(context)
        }

        deinit { scheduledWork?.cancel() }
    }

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

    struct Dependencies<Context, Source, Reason> {
        let readActual: () -> Source
        let rule: (Context) -> (inputSource: Source, reason: Reason)?
        /// True means the system accepted the request, not that an asynchronous
        /// input method has already finished switching.
        let select: (Source, Context?, LateCompletionCorrection<Context, Source>?) -> Bool
        let cache: (Context, Source) -> Void
        let noChanges: Reason
        let system: Reason
        let shouldDeferSelection: (Context, Bool) -> Bool
        let didFinishContext: () -> Void
        let didObserveExternalChange: () -> Void
        let now: () -> TimeInterval
        let selectionIntentLifetime: TimeInterval
        let enqueueLateCorrection: (LateCompletionCorrection<Context, Source>) -> Void
        let hasPendingAutomaticSelection: () -> Bool
        let shouldDeferLateCorrection: (LateCompletionCorrection<Context, Source>) -> Bool

        init(
            readActual: @escaping () -> Source,
            rule: @escaping (Context) -> (inputSource: Source, reason: Reason)?,
            select: @escaping (Source, Context?, LateCompletionCorrection<Context, Source>?) -> Bool,
            cache: @escaping (Context, Source) -> Void,
            noChanges: Reason,
            system: Reason,
            shouldDeferSelection: @escaping (Context, Bool) -> Bool = { _, _ in false },
            didFinishContext: @escaping () -> Void = {},
            didObserveExternalChange: @escaping () -> Void = {},
            now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            selectionIntentLifetime: TimeInterval = 1,
            enqueueLateCorrection: @escaping (LateCompletionCorrection<Context, Source>) -> Void = { _ in },
            hasPendingAutomaticSelection: @escaping () -> Bool = { false },
            shouldDeferLateCorrection: @escaping (LateCompletionCorrection<Context, Source>) -> Bool = { _ in false }
        ) {
            self.readActual = readActual
            self.rule = rule
            self.select = select
            self.cache = cache
            self.noChanges = noChanges
            self.system = system
            self.shouldDeferSelection = shouldDeferSelection
            self.didFinishContext = didFinishContext
            self.didObserveExternalChange = didObserveExternalChange
            self.now = now
            self.selectionIntentLifetime = max(0, selectionIntentLifetime)
            self.enqueueLateCorrection = enqueueLateCorrection
            self.hasPendingAutomaticSelection = hasPendingAutomaticSelection
            self.shouldDeferLateCorrection = shouldDeferLateCorrection
        }
    }

    /// Source identity always matters, even when there is no application context.
    static func same<Context, Source: Equatable, Reason>(
        _ lhs: Snapshot<Context, Source, Reason>,
        _ rhs: Snapshot<Context, Source, Reason>,
        sameContext: (Context, Context) -> Bool
    ) -> Bool {
        guard lhs.inputSource == rhs.inputSource else { return false }
        switch (lhs.appKind, rhs.appKind) {
        case (nil, nil): return true
        case let (.some(a), .some(b)): return sameContext(a, b)
        default: return false
        }
    }

    /// The single reducer shared by runtime switching and its tests.
    /// Actual changes are reconciled before resolving the new context's rule.
    /// An accepted request is not evidence of a new manual history choice.
    static func reduce<Context, Source: Equatable, Reason>(
        _ state: Snapshot<Context, Source, Reason>,
        _ action: Action<Context, Source>,
        deps: Dependencies<Context, Source, Reason>,
        sameContext: (Context, Context) -> Bool = { _, _ in false }
    ) -> Snapshot<Context, Source, Reason> {
        let liveIntent = state.pendingSelection.flatMap { $0.expiresAt > deps.now() ? $0 : nil }

        func completesRequest(_ actual: Source) -> Bool {
            liveIntent.map { $0.requestedSource == actual && $0.baselineSource != actual } ?? false
        }

        func update(
            _ context: Context?, _ source: Source, _ reason: Reason,
            pendingSelection: SelectionIntent<Context, Source>? = nil
        ) -> Snapshot<Context, Source, Reason> {
            if let context = context { deps.cache(context, source) }
            return Snapshot(appKind: context, inputSource: source, inputSourceChangeReason: reason,
                            actualSource: source, pendingSelection: pendingSelection)
        }

        func observe(_ actual: Source, cacheChangesFor context: Context?) -> Snapshot<Context, Source, Reason> {
            let changed = actual != state.actualSource
            let completedRequest = completesRequest(actual)
            if changed, !completedRequest {
                deps.didObserveExternalChange()
                // This is a newly observed source, not the unchanged baseline
                // of an accepted request. A context-edge read can recover a
                // notification that arrived late, but TIS cannot distinguish
                // manual input from macOS's own focus-related source changes.
                if let context { deps.cache(context, actual) }
            } else if changed, completedRequest, let context, let liveIntent,
                      sameContext(context, liveIntent.context),
                      deps.rule(context)?.inputSource == actual {
                // A confirmed selection in its original context has the usual
                // default/history cleanup. A late completion elsewhere must
                // not become that other context's remembered manual choice,
                // nor override a rule edited since the request was accepted.
                deps.cache(context, actual)
            }
            let reason = actual == state.inputSource ? deps.noChanges : deps.system
            let correction = state.pendingCorrection.flatMap { $0.expiresAt > deps.now() ? $0 : nil }
            return Snapshot(appKind: state.appKind, inputSource: actual, inputSourceChangeReason: reason,
                            actualSource: actual, pendingSelection: changed ? nil : liveIntent,
                            pendingCorrection: changed ? nil : correction)
        }

        func retiringCorrection(_ snapshot: Snapshot<Context, Source, Reason>) -> Snapshot<Context, Source, Reason> {
            Snapshot(appKind: snapshot.appKind, inputSource: snapshot.inputSource,
                     inputSourceChangeReason: snapshot.inputSourceChangeReason,
                     actualSource: snapshot.actualSource, pendingSelection: snapshot.pendingSelection)
        }

        func evaluate(
            _ app: Context, observed: Snapshot<Context, Source, Reason>,
            correction: LateCompletionCorrection<Context, Source>? = nil
        ) -> Snapshot<Context, Source, Reason> {
            let actual = observed.actualSource
            if let rule = deps.rule(app) {
                // Rule lookup can take time. The deadline applies to dispatch,
                // not just admission; native selection cannot be interrupted.
                if let correction, correction.expiresAt <= deps.now() {
                    return retiringCorrection(observed)
                }
                if actual == rule.inputSource {
                    deps.didFinishContext()
                    return update(app, actual, deps.noChanges, pendingSelection: observed.pendingSelection)
                }
                let externalChange = actual != state.actualSource && !completesRequest(actual)
                let deferred = correction.map(deps.shouldDeferLateCorrection)
                    ?? deps.shouldDeferSelection(app, externalChange)
                if deferred {
                    return Snapshot(appKind: app, inputSource: actual,
                                    inputSourceChangeReason: observed.inputSourceChangeReason,
                                    actualSource: actual, pendingSelection: observed.pendingSelection,
                                    pendingCorrection: correction)
                }
                if let correction, correction.expiresAt <= deps.now() {
                    return retiringCorrection(observed)
                }
                let accepted = deps.select(rule.inputSource, app, correction)
                let readback = deps.readActual()
                deps.didFinishContext()
                let completedPriorIntent = observed.pendingSelection.flatMap { intent -> SelectionIntent<Context, Source>? in
                    guard intent.expiresAt > deps.now(),
                          intent.requestedSource == readback,
                          intent.baselineSource != readback else { return nil }
                    return intent
                }
                guard accepted else {
                    // Rejection alone must preserve the restore target. A
                    // different actual readback is still a new observation:
                    // remember it before advancing the baseline, or a later
                    // identical notification can no longer account for it.
                    if readback != actual {
                        if let intent = completedPriorIntent {
                            // Use the intent remaining AFTER the context-edge
                            // sample. An old automatic completion belongs only
                            // to its original context and still-current target.
                            if sameContext(app, intent.context), rule.inputSource == readback {
                                deps.cache(app, readback)
                            }
                        } else {
                            deps.didObserveExternalChange()
                            deps.cache(app, readback)
                        }
                    }
                    let reason = readback == state.inputSource ? deps.noChanges : deps.system
                    return Snapshot(appKind: app, inputSource: readback, inputSourceChangeReason: reason,
                                    actualSource: readback,
                                    pendingSelection: readback == actual ? observed.pendingSelection : nil)
                }
                if readback == rule.inputSource {
                    return update(app, readback, rule.reason)
                }
                if readback != actual, completedPriorIntent == nil {
                    // A different actual choice won during the request. Do not
                    // replace it with an optimistic target or retry the request.
                    deps.didObserveExternalChange()
                    return update(app, readback, deps.system)
                }
                // Keep only one short-lived provenance record. Expiration
                // retires attribution, not the saved restore target. An old,
                // unchanged sample can repair display state without rewriting
                // history; a confirmed target followed by a manual switch back
                // is a real change and is remembered normally.
                // A prior request's completion is not a manual choice here.
                // Retain the newly accepted target against the fresh baseline
                // so its later completion keeps its own context attribution.
                let intent = SelectionIntent(context: app, requestedSource: rule.inputSource, baselineSource: readback,
                                             expiresAt: correction?.expiresAt ?? deps.now() + deps.selectionIntentLifetime,
                                             allowsLateCorrection: correction == nil)
                return Snapshot(appKind: app, inputSource: readback == actual ? rule.inputSource : readback,
                                inputSourceChangeReason: readback == actual ? rule.reason : deps.system,
                                actualSource: readback, pendingSelection: intent)
            }
            // An old automatic completion is not a manual choice to remember
            // merely because its current rule disappeared or became unavailable.
            if correction != nil { return retiringCorrection(observed) }
            deps.didFinishContext()
            return update(app, actual, observed.inputSourceChangeReason, pendingSelection: observed.pendingSelection)
        }

        switch action {
        case .start:
            return state
        case let .contextObserved(app):
            let observed = observe(deps.readActual(), cacheChangesFor: app == nil ? nil : state.appKind)
            return Snapshot(appKind: app, inputSource: observed.inputSource,
                            inputSourceChangeReason: observed.inputSourceChangeReason,
                            actualSource: observed.actualSource,
                            pendingSelection: app == nil ? nil : observed.pendingSelection)
        case let .appChanged(app):
            // A fresh context/rule event supersedes any queued correction, even
            // if final publication is deduplicated because its value is equal.
            let observed = observe(deps.readActual(), cacheChangesFor: state.appKind)
            return evaluate(app, observed: retiringCorrection(observed))
        case let .inputSourceChanged(source):
            let observed = observe(source, cacheChangesFor: state.appKind)
            guard source != state.actualSource, completesRequest(source),
                  let liveIntent, liveIntent.allowsLateCorrection,
                  let context = state.appKind,
                  !deps.hasPendingAutomaticSelection(),
                  let rule = deps.rule(context), rule.inputSource != source,
                  liveIntent.expiresAt > deps.now()
            else { return observed }
            let correction = LateCompletionCorrection(
                context: context, expectedActualSource: source, expiresAt: liveIntent.expiresAt
            )
            // The relay admits this now but executes it only after this scan
            // and its publication finish. Repeated samples cannot spend it again.
            deps.enqueueLateCorrection(correction)
            return Snapshot(appKind: observed.appKind, inputSource: observed.inputSource,
                            inputSourceChangeReason: observed.inputSourceChangeReason,
                            actualSource: observed.actualSource, pendingCorrection: correction)
        case let .correctLateSelection(correction):
            guard state.pendingCorrection === correction else { return state }
            guard !deps.hasPendingAutomaticSelection(), liveIntent == nil else { return state }
            guard correction.expiresAt > deps.now(),
                  let context = state.appKind, sameContext(context, correction.context)
            else { return retiringCorrection(state) }
            let actual = deps.readActual()
            let observed = observe(actual, cacheChangesFor: state.appKind)
            guard actual == correction.expectedActualSource,
                  observed.pendingCorrection === correction else { return observed }
            return evaluate(context, observed: observed, correction: correction)
        }
    }

    /// Actual Combine .scan -> final .removeDuplicates pipeline used by both clients.
    /// Dependencies are acquired PER ACTION through a weak-owner provider: when the
    /// owner is gone, the scan returns its accumulator without effects.
    /// Contract: deliver all actions/tokens serially on MainActor. The actor on this
    /// factory does not itself reschedule asynchronous Combine publisher deliveries.
    /// Non-reentrant delivery is required; nested feedback has its own test.
    static func states<Context, Source: Equatable, Reason>(
        actions: AnyPublisher<Action<Context, Source>, Never>,
        initial: Snapshot<Context, Source, Reason>,
        dependencies: @escaping () -> Dependencies<Context, Source, Reason>?,
        sameContext: @escaping (Context, Context) -> Bool
    ) -> AnyPublisher<Snapshot<Context, Source, Reason>, Never> {
        actions
            .scan(initial) { current, action in
                guard let deps = dependencies() else { return current }
                return reduce(current, action, deps: deps, sameContext: sameContext)
            }
            .removeDuplicates(by: { same($0, $1, sameContext: sameContext) })
            .eraseToAnyPublisher()
    }

    /// Every delivered token reads the source AT DELIVERY TIME. No pre-reducer dedup.
    static func observations<Source>(
        tokens: AnyPublisher<Void, Never>,
        readActual: @escaping () -> Source,
        observed: @escaping (Source) -> Void
    ) -> AnyPublisher<Source, Never> {
        tokens.map { _ in readActual() }
            .handleEvents(receiveOutput: observed)
            .eraseToAnyPublisher()
    }

    /// The heartbeat subscription is independent of select requests. Its owner
    /// MUST hold the returned cancellable; cancellation is handled by its deinit.
    static func connectHeartbeat(
        tokens: AnyPublisher<Void, Never>,
        deliver: @escaping () -> Void
    ) -> AnyCancellable {
        tokens.sink { _ in deliver() }
    }
}
