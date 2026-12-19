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
        let pendingSelections: [SelectionIntent<Context, Source>]
        let pendingCorrection: LateCompletionCorrection<Context, Source>?

        init(
            appKind: Context?, inputSource: Source, inputSourceChangeReason: Reason,
            actualSource: Source? = nil, pendingSelections: [SelectionIntent<Context, Source>] = [],
            pendingCorrection: LateCompletionCorrection<Context, Source>? = nil
        ) {
            self.appKind = appKind
            self.inputSource = inputSource
            self.inputSourceChangeReason = inputSourceChangeReason
            self.actualSource = actualSource ?? inputSource
            self.pendingSelections = Array(pendingSelections.suffix(10))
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

    struct RejectedSelection<Context, Source> {
        let context: Context
        let target: Source
        let baseline: Source
        let expiresAt: TimeInterval
    }

    enum Action<Context, Source> {
        case start
        case appChanged(Context)
        case deferredContext(Context)
        case retryRejected(RejectedSelection<Context, Source>)
        case contextObserved(Context?)
        case inputSourceChanged(Source)
        case correctLateSelection(LateCompletionCorrection<Context, Source>)
    }

    struct Dependencies<Context, Source, Reason> {
        let readActual: () -> Source
        let rule: (Context) -> (inputSource: Source, reason: Reason)?
        let select: (Source, Source, Context, LateCompletionCorrection<Context, Source>?) -> InputSelectionResult
        let cache: (Context, Source) -> Void
        let noChanges: Reason
        let system: Reason
        let shouldDeferSelection: (Context, Bool) -> Bool
        let didFinishContext: () -> Void
        let didObserveExternalChange: () -> Void
        let now: () -> TimeInterval
        let selectionIntentLifetime: TimeInterval
        let enqueueLateCorrection: (LateCompletionCorrection<Context, Source>) -> Void
        let enqueueRetry: (RejectedSelection<Context, Source>) -> Void
        let hasCurrentFocus: (Context) -> Bool
        let hasPendingAutomaticSelection: () -> Bool
        let shouldDeferLateCorrection: (LateCompletionCorrection<Context, Source>) -> Bool

        init(
            readActual: @escaping () -> Source,
            rule: @escaping (Context) -> (inputSource: Source, reason: Reason)?,
            select: @escaping (Source, Source, Context, LateCompletionCorrection<Context, Source>?) -> InputSelectionResult,
            cache: @escaping (Context, Source) -> Void,
            noChanges: Reason,
            system: Reason,
            shouldDeferSelection: @escaping (Context, Bool) -> Bool = { _, _ in false },
            didFinishContext: @escaping () -> Void = {},
            didObserveExternalChange: @escaping () -> Void = {},
            now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            selectionIntentLifetime: TimeInterval = 1,
            enqueueLateCorrection: @escaping (LateCompletionCorrection<Context, Source>) -> Void = { _ in },
            enqueueRetry: @escaping (RejectedSelection<Context, Source>) -> Void = { _ in },
            hasCurrentFocus: @escaping (Context) -> Bool = { _ in false },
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
            self.enqueueRetry = enqueueRetry
            self.hasCurrentFocus = hasCurrentFocus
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
        typealias Intent = SelectionIntent<Context, Source>
        typealias State = Snapshot<Context, Source, Reason>
        let live = state.pendingSelections.filter { $0.expiresAt > deps.now() }

        func match(_ actual: Source, in intents: [Intent]) -> Intent? {
            intents.last { $0.requestedSource == actual && $0.baselineSource != actual && $0.expiresAt > deps.now() }
        }

        func update(_ app: Context, _ actual: Source, _ reason: Reason, retaining intents: [Intent]) -> State {
            deps.cache(app, actual)
            return State(appKind: app, inputSource: actual, inputSourceChangeReason: reason,
                         actualSource: actual, pendingSelections: intents)
        }

        // Retire all requests for a confirmed target. An unrelated external
        // choice revokes the entire attribution window, including older requests.
        func observe(_ actual: Source, cacheChangesFor context: Context?) -> State {
            let changed = actual != state.actualSource
            var remaining = live
            if changed {
                if let completed = match(actual, in: live) {
                    remaining.removeAll { $0.requestedSource == actual }
                    if let context, sameContext(context, completed.context), deps.rule(context)?.inputSource == actual {
                        deps.cache(context, actual)
                    }
                } else {
                    remaining.removeAll()
                    deps.didObserveExternalChange()
                    if let context { deps.cache(context, actual) }
                }
            }
            let correction = state.pendingCorrection.flatMap { $0.expiresAt > deps.now() ? $0 : nil }
            return State(appKind: state.appKind, inputSource: actual,
                         inputSourceChangeReason: actual == state.inputSource ? deps.noChanges : deps.system,
                         actualSource: actual, pendingSelections: remaining, pendingCorrection: changed ? nil : correction)
        }

        func retiringCorrection(_ snapshot: State) -> State {
            State(appKind: snapshot.appKind, inputSource: snapshot.inputSource,
                  inputSourceChangeReason: snapshot.inputSourceChangeReason,
                  actualSource: snapshot.actualSource, pendingSelections: snapshot.pendingSelections)
        }

        func evaluate(
            _ app: Context, observed: State,
            correction: LateCompletionCorrection<Context, Source>? = nil,
            retry: RejectedSelection<Context, Source>? = nil,
            delayed: Bool = false
        ) -> State {
            let actual = observed.actualSource
            guard let rule = deps.rule(app) else {
                if correction != nil || retry != nil { return retiringCorrection(observed) }
                deps.didFinishContext()
                if actual != state.actualSource, match(actual, in: live) != nil {
                    // A completed during the A -> B edge. Even if B has no
                    // default, its first manual choice is still unknown.
                    return State(appKind: app, inputSource: actual, inputSourceChangeReason: observed.inputSourceChangeReason,
                                 actualSource: actual, pendingSelections: observed.pendingSelections)
                }
                return update(app, actual, observed.inputSourceChangeReason, retaining: observed.pendingSelections)
            }
            if let retry, rule.inputSource != retry.target || actual != retry.baseline { return observed }
            let deadline = correction?.expiresAt ?? retry?.expiresAt ?? .infinity
            guard deps.now() < deadline else { return retiringCorrection(observed) }
            if actual == rule.inputSource {
                deps.didFinishContext()
                return update(app, actual, deps.noChanges, retaining: observed.pendingSelections)
            }
            let externalChange = actual != state.actualSource && match(actual, in: live) == nil
            let deferred = correction.map(deps.shouldDeferLateCorrection)
                ?? deps.shouldDeferSelection(app, externalChange)
            if deferred {
                return State(appKind: app, inputSource: actual, inputSourceChangeReason: observed.inputSourceChangeReason,
                             actualSource: actual, pendingSelections: observed.pendingSelections,
                             pendingCorrection: correction)
            }
            let started = deps.now()
            guard started < deadline else { return retiringCorrection(observed) }
            let authorization = correction ?? ((retry != nil || delayed) ?
                LateCompletionCorrection(context: app, expectedActualSource: actual, expiresAt: deadline) : nil)
            let outcome = deps.select(rule.inputSource, actual, app, authorization)
            let readback = deps.readActual()
            deps.didFinishContext()
            var remaining = observed.pendingSelections.filter { $0.expiresAt > deps.now() }
            let completed = match(readback, in: remaining)
            if readback != actual {
                remaining.removeAll { $0.requestedSource == readback }
            }
            guard outcome == .accepted || outcome == .unchanged else {
                if readback != actual {
                    if let intent = completed {
                        if sameContext(app, intent.context), rule.inputSource == readback { deps.cache(app, readback) }
                    } else {
                        deps.didObserveExternalChange()
                        remaining.removeAll()
                        deps.cache(app, readback)
                    }
                } else if outcome.retryable, correction == nil, retry == nil {
                    deps.enqueueRetry(.init(context: app, target: rule.inputSource, baseline: actual,
                                            expiresAt: started + deps.selectionIntentLifetime))
                }
                return State(appKind: app, inputSource: readback,
                             inputSourceChangeReason: readback == state.inputSource ? deps.noChanges : deps.system,
                             actualSource: readback, pendingSelections: remaining)
            }
            if readback == rule.inputSource {
                remaining.removeAll { $0.requestedSource == rule.inputSource }
                return update(app, readback, rule.reason, retaining: remaining)
            }
            if outcome == .unchanged || (readback != actual && completed == nil) {
                deps.didObserveExternalChange()
                return update(app, readback, deps.system, retaining: [])
            }
            // A late completion of A during B is neither a manual choice in B
            // nor evidence that B has completed. Preserve both attributions.
            let expires = min(deadline, started + deps.selectionIntentLifetime)
            if expires > deps.now() {
                remaining.removeAll { $0.requestedSource == rule.inputSource }
                remaining.append(Intent(context: app, requestedSource: rule.inputSource, baselineSource: readback,
                                        expiresAt: expires, allowsLateCorrection: correction == nil))
            }
            return State(appKind: app, inputSource: readback == actual ? rule.inputSource : readback,
                         inputSourceChangeReason: readback == actual ? rule.reason : deps.system,
                         actualSource: readback, pendingSelections: remaining)
        }

        switch action {
        case .start: return state
        case let .contextObserved(app):
            let observed = observe(deps.readActual(), cacheChangesFor: app == nil ? nil : state.appKind)
            return State(appKind: app, inputSource: observed.inputSource,
                         inputSourceChangeReason: observed.inputSourceChangeReason, actualSource: observed.actualSource,
                         pendingSelections: app == nil ? observed.pendingSelections.map {
                             // Context loss revokes execution, not provenance. A
                             // late completion after reentry is still automatic.
                             Intent(context: $0.context, requestedSource: $0.requestedSource,
                                    baselineSource: $0.baselineSource, expiresAt: $0.expiresAt,
                                    allowsLateCorrection: false)
                         } : observed.pendingSelections)
        case let .appChanged(app):
            let observed = observe(deps.readActual(), cacheChangesFor: state.appKind)
            return evaluate(app, observed: retiringCorrection(observed))
        case let .deferredContext(app):
            guard let current = state.appKind, sameContext(current, app), deps.hasCurrentFocus(app) else { return state }
            let observed = observe(deps.readActual(), cacheChangesFor: current)
            if observed.actualSource != state.actualSource && match(observed.actualSource, in: live) == nil {
                return observed
            }
            return evaluate(app, observed: retiringCorrection(observed), delayed: true)
        case let .retryRejected(retry):
            guard let app = state.appKind, sameContext(app, retry.context), !deps.hasPendingAutomaticSelection(),
                  state.actualSource == retry.baseline, retry.expiresAt > deps.now(), deps.hasCurrentFocus(app)
            else { return state }
            let observed = observe(deps.readActual(), cacheChangesFor: app)
            guard observed.actualSource == retry.baseline else { return observed }
            return evaluate(app, observed: observed, retry: retry)
        case let .inputSourceChanged(source):
            let observed = observe(source, cacheChangesFor: state.appKind)
            guard source != state.actualSource, let completed = match(source, in: live),
                  completed.allowsLateCorrection, let context = state.appKind,
                  !deps.hasPendingAutomaticSelection(),
                  let rule = deps.rule(context), rule.inputSource != source,
                  !observed.pendingSelections.contains(where: { $0.requestedSource == rule.inputSource }),
                  completed.expiresAt > deps.now()
            else { return observed }
            let correction = LateCompletionCorrection(
                context: context, expectedActualSource: source, expiresAt: completed.expiresAt
            )
            deps.enqueueLateCorrection(correction)
            return State(appKind: observed.appKind, inputSource: observed.inputSource,
                         inputSourceChangeReason: observed.inputSourceChangeReason, actualSource: observed.actualSource,
                         pendingSelections: observed.pendingSelections, pendingCorrection: correction)
        case let .correctLateSelection(correction):
            guard state.pendingCorrection === correction else { return state }
            // A duplicate delivery cannot revoke its already deferred original.
            guard !deps.hasPendingAutomaticSelection() else { return state }
            guard correction.expiresAt > deps.now(),
                  let context = state.appKind, sameContext(context, correction.context), deps.hasCurrentFocus(context)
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
