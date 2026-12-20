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
        var pendingCorrection: AutomaticRequest<Context, Source>?

        init(
            appKind: Context?, inputSource: Source, inputSourceChangeReason: Reason,
            actualSource: Source? = nil, pendingSelections: [SelectionIntent<Context, Source>] = [],
            pendingCorrection: AutomaticRequest<Context, Source>? = nil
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

    /// One immutable request survives throttling, browser verification and
    /// inconclusive AX reads. Only a real busy response can create a retry.
    /// Corrections also require identity equality in the scan accumulator.
    final class AutomaticRequest<Context, Source> {
        enum Purpose {
            case deferred
            case retry(target: Source, baseline: Source)
            case correction(baseline: Source)
        }

        let context: Context
        let purpose: Purpose
        let expiresAt: TimeInterval
        let revision: UInt

        init(context: Context, purpose: Purpose, expiresAt: TimeInterval, revision: UInt) {
            self.context = context
            self.purpose = purpose
            self.expiresAt = expiresAt
            self.revision = revision
        }

        var isCorrection: Bool {
            if case .correction = purpose { return true }
            return false
        }
    }

    enum Action<Context, Source> {
        case start
        case appChanged(Context, protectHandoff: Bool = false)
        case resume(AutomaticRequest<Context, Source>, focusCheck: Int = 0)
        case contextObserved(Context?, pageHandoff: Bool = false)
        case inputSourceChanged(Source)
    }

    struct Dependencies<Context, Source, Reason> {
        typealias Event = Action<Context, Source>
        typealias Select = (Source, Source, Context, @escaping () -> SelectionAuthorization) -> InputSelectionResult

        let readActual: () -> Source?
        let sourcesReady: () -> Bool
        let rule: (Context) -> (inputSource: Source, reason: Reason)?
        let select: Select
        let noChanges: Reason
        let system: Reason
        let gate: AutomaticContextGate<Event>?
        let didObserveExternalChange: (Source, Context?) -> Void
        let now: () -> TimeInterval
        let selectionIntentLifetime: TimeInterval
        let enqueueLateCorrection: (AutomaticRequest<Context, Source>) -> Void
        let selectionFocus: (Context) -> SelectionAuthorization
        let observedOwner: (Context) -> Context?

        init(
            readActual: @escaping () -> Source?,
            sourcesReady: @escaping () -> Bool = { true },
            rule: @escaping (Context) -> (inputSource: Source, reason: Reason)?,
            select: @escaping Select,
            noChanges: Reason,
            system: Reason,
            gate: AutomaticContextGate<Event>? = nil,
            didObserveExternalChange: @escaping (Source, Context?) -> Void = { _, _ in },
            now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            selectionIntentLifetime: TimeInterval = 1,
            enqueueLateCorrection: @escaping (AutomaticRequest<Context, Source>) -> Void = { _ in },
            selectionFocus: @escaping (Context) -> SelectionAuthorization = { _ in .revoked },
            observedOwner: @escaping (Context) -> Context? = { $0 }
        ) {
            self.readActual = readActual
            self.sourcesReady = sourcesReady
            self.rule = rule
            self.select = select
            self.noChanges = noChanges
            self.system = system
            self.gate = gate
            self.didObserveExternalChange = didObserveExternalChange
            self.now = now
            self.selectionIntentLifetime = max(0, selectionIntentLifetime)
            self.enqueueLateCorrection = enqueueLateCorrection
            self.selectionFocus = selectionFocus
            self.observedOwner = observedOwner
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
    static func reduce<Context, Source: Equatable, Reason>(
        _ state: Snapshot<Context, Source, Reason>,
        _ action: Action<Context, Source>,
        deps: Dependencies<Context, Source, Reason>,
        sameContext: (Context, Context) -> Bool = { _, _ in false }
    ) -> Snapshot<Context, Source, Reason> {
        typealias Intent = SelectionIntent<Context, Source>
        typealias State = Snapshot<Context, Source, Reason>
        let gate = deps.gate
        var revision: UInt { gate?.revision ?? 0 }
        let live = state.pendingSelections.filter { $0.expiresAt > deps.now() }

        func externalChange(_ source: Source, in context: Context?) {
            gate?.invalidate()
            deps.didObserveExternalChange(source, context)
        }

        func match(_ actual: Source, in intents: [Intent]) -> Intent? {
            intents.last { $0.requestedSource == actual && $0.baselineSource != actual && $0.expiresAt > deps.now() }
        }

        func update(_ app: Context, _ actual: Source, _ reason: Reason, retaining intents: [Intent]) -> State {
            State(appKind: app, inputSource: actual, inputSourceChangeReason: reason,
                  actualSource: actual, pendingSelections: intents)
        }

        // Retire all requests for a confirmed target. An unrelated external
        // choice revokes the entire attribution window, including older requests.
        func observe(_ actual: Source, in context: Context?, independent: Bool = false) -> State {
            let changed = actual != state.actualSource
            var remaining = live
            if changed {
                if match(actual, in: live) != nil {
                    remaining.removeAll { $0.requestedSource == actual }
                } else {
                    remaining.removeAll()
                    let owner = independent ? context.flatMap(deps.observedOwner) : context
                    let confirmed = context.flatMap { prior in
                        owner.flatMap { sameContext(prior, $0) ? prior : nil }
                    }
                    externalChange(actual, in: confirmed)
                }
            }
            let correction = state.pendingCorrection.flatMap { $0.expiresAt > deps.now() ? $0 : nil }
            return State(appKind: state.appKind, inputSource: actual,
                         inputSourceChangeReason: actual == state.inputSource ? deps.noChanges : deps.system,
                         actualSource: actual, pendingSelections: remaining,
                         pendingCorrection: changed ? nil : correction)
        }

        func retiringCorrection(_ snapshot: State) -> State {
            var result = snapshot
            result.pendingCorrection = nil
            return result
        }

        typealias Request = AutomaticRequest<Context, Source>

        func isLive(_ request: Request) -> Bool {
            request.revision == revision && deps.now() < request.expiresAt
        }

        func awaitingVerification(_ request: Request, check: Int, observed: State) -> State {
            // Even the first, immediate write can become pending. Publish
            // the new owner, while keeping the last *valid* source sample.
            let held = State(appKind: request.context, inputSource: observed.inputSource,
                            inputSourceChangeReason: observed.inputSourceChangeReason,
                             actualSource: observed.actualSource, pendingSelections: observed.pendingSelections,
                             pendingCorrection: request.isCorrection ? request : nil)
            guard isLive(request) else { return retiringCorrection(held) }
            // An in-flight page has an explicit completion signal. Wait for it
            // without spending an AX check or a further 80 ms of the deadline.
            if gate?.deferSelectionIfNeeded(.resume(request, focusCheck: check)) == true { return held }
            let delays: [TimeInterval] = [0.08, 0.12, 0.20, 0.32]
            guard delays.indices.contains(check),
                  deps.now() + delays[check] < request.expiresAt,
                  gate?.scheduleIfIdle(.resume(request, focusCheck: check + 1), after: delays[check]) == true
            else { return retiringCorrection(held) }
            return held
        }

        func evaluate(
            _ app: Context, observed: State, resuming pending: Request? = nil, focusCheck: Int = 0
        ) -> State {
            let actual = observed.actualSource
            let request = pending ?? Request(context: app, purpose: .deferred,
                expiresAt: deps.now() + deps.selectionIntentLifetime, revision: revision)
            // A temporarily unavailable list is distinct from an empty rule.
            guard deps.sourcesReady() else {
                return awaitingVerification(request, check: focusCheck, observed: observed)
            }
            let rule = deps.rule(app)
            guard isLive(request) else {
                // An expired write never revokes the already-observed app edge.
                return State(appKind: app, inputSource: actual, inputSourceChangeReason: observed.inputSourceChangeReason,
                             actualSource: actual, pendingSelections: observed.pendingSelections)
            }
            guard let rule else {
                guard case .deferred = request.purpose else { return retiringCorrection(observed) }
                gate?.cancelPending()
                return update(app, actual, observed.inputSourceChangeReason, retaining: observed.pendingSelections)
            }
            if case .retry(let target, _) = request.purpose, rule.inputSource != target { return observed }
            if actual == rule.inputSource {
                gate?.cancelPending()
                return update(app, actual, deps.noChanges, retaining: observed.pendingSelections)
            }
            let external = actual != state.actualSource && match(actual, in: live) == nil
            if gate?.deferSelectionIfNeeded(.resume(request, focusCheck: focusCheck),
                                             externalChangeDuringEvaluation: external) == true {
                return State(appKind: app, inputSource: actual, inputSourceChangeReason: observed.inputSourceChangeReason,
                             actualSource: actual, pendingSelections: observed.pendingSelections,
                             pendingCorrection: request.isCorrection ? request : nil)
            }
            var canAttributeReadback = true
            let outcome = deps.select(rule.inputSource, actual, app) {
                // Resolve the native target first. Recheck after AX, then after
                // the last source read, so neither can outlive the revision.
                canAttributeReadback = false
                guard isLive(request) else { return .revoked }
                let focus = deps.selectionFocus(app)
                guard focus != .revoked, isLive(request) else { return .revoked }
                canAttributeReadback = focus == .allowed
                guard let current = deps.readActual() else { return .pendingSource }
                guard current == actual, isLive(request) else { return .revoked }
                return focus
            }
            let confirmed = deps.readActual()
            // A missing readback cannot confirm an accepted selection.
            let readback = confirmed ?? actual
            if (outcome == .pendingFocus || outcome == .pendingSource), readback == actual {
                return awaitingVerification(request, check: focusCheck, observed: observed)
            }
            if request.revision == revision { gate?.cancelPending() }
            var remaining = observed.pendingSelections.filter { $0.expiresAt > deps.now() }
            let completed = match(readback, in: remaining)
            if readback != actual {
                remaining.removeAll { $0.requestedSource == readback }
            }
            guard outcome == .accepted || outcome == .unchanged else {
                if readback != actual {
                    if completed == nil {
                        externalChange(readback, in: canAttributeReadback ? app : nil)
                        remaining.removeAll()
                    }
                } else if outcome.retryable, case .deferred = request.purpose, isLive(request),
                          deps.now() + 0.18 < request.expiresAt {
                    let retry = Request(context: app, purpose: .retry(target: rule.inputSource, baseline: actual),
                                        expiresAt: request.expiresAt, revision: request.revision)
                    gate?.scheduleIfIdle(.resume(retry), after: 0.18)
                }
                return State(appKind: app, inputSource: readback,
                             inputSourceChangeReason: readback == state.inputSource ? deps.noChanges : deps.system,
                             actualSource: readback, pendingSelections: remaining)
            }
            if outcome == .unchanged && confirmed == nil {
                return State(appKind: app, inputSource: actual, inputSourceChangeReason: deps.noChanges,
                             actualSource: actual, pendingSelections: remaining)
            }
            if readback == rule.inputSource {
                remaining.removeAll { $0.requestedSource == rule.inputSource }
                return update(app, readback, rule.reason, retaining: remaining)
            }
            if outcome == .unchanged || (readback != actual && completed == nil) {
                externalChange(readback, in: app)
                return update(app, readback, deps.system, retaining: [])
            }
            // A late completion of A during B is neither a manual choice in B
            // nor evidence that B has completed. Preserve both attributions.
            let expires = request.expiresAt
            if expires > deps.now() {
                remaining.removeAll { $0.requestedSource == rule.inputSource }
                remaining.append(Intent(context: app, requestedSource: rule.inputSource, baselineSource: readback,
                                        expiresAt: expires, allowsLateCorrection: !request.isCorrection))
            }
            return State(appKind: app, inputSource: readback == actual ? rule.inputSource : readback,
                         inputSourceChangeReason: readback == actual ? rule.reason : deps.system,
                         actualSource: readback, pendingSelections: remaining)
        }

        switch action {
        case .start: return state
        case let .contextObserved(app, pageHandoff):
            let owner = app == nil ? nil : (pageHandoff ? app : state.appKind)
            let observed = deps.readActual().map { observe($0, in: owner) } ?? state
            let retained = app == nil ? observed.pendingSelections.map {
                // A late completion still belongs to its request after context
                // loss, but it cannot authorize a correction in another session.
                Intent(context: $0.context, requestedSource: $0.requestedSource,
                       baselineSource: $0.baselineSource, expiresAt: $0.expiresAt,
                       allowsLateCorrection: false)
            } : observed.pendingSelections
            return State(appKind: app, inputSource: observed.inputSource,
                         inputSourceChangeReason: observed.inputSourceChangeReason,
                         actualSource: observed.actualSource, pendingSelections: retained)
        case let .appChanged(app, protectHandoff):
            guard let actual = deps.readActual() else {
                let request = Request(context: app, purpose: .deferred,
                                      expiresAt: deps.now() + deps.selectionIntentLifetime, revision: revision)
                return awaitingVerification(request, check: 0, observed: state)
            }
            let observed = observe(actual, in: protectHandoff ? nil : state.appKind)
            if protectHandoff, actual != state.actualSource, match(actual, in: live) == nil {
                return State(appKind: app, inputSource: actual, inputSourceChangeReason: observed.inputSourceChangeReason,
                             actualSource: actual, pendingSelections: observed.pendingSelections)
            }
            return evaluate(app, observed: retiringCorrection(observed))
        case let .resume(request, check):
            // A duplicate callback must not spend or revoke a pending ticket.
            guard gate?.hasPendingContext != true else { return state }
            if request.isCorrection && state.pendingCorrection !== request { return state }
            guard isLive(request), let app = state.appKind, sameContext(app, request.context) else {
                return state.pendingCorrection === request ? retiringCorrection(state) : state
            }
            switch deps.selectionFocus(app) {
            case .pendingFocus, .pendingSource: return awaitingVerification(request, check: check, observed: state)
            case .revoked:
                // The source may have changed without a notification while
                // waiting. Reconcile it without attributing it to a stale owner.
                let observed = deps.readActual().map { observe($0, in: nil) }
                return retiringCorrection(observed ?? state)
            case .allowed: break
            }
            guard isLive(request) else { return retiringCorrection(state) }
            guard let actual = deps.readActual() else {
                return awaitingVerification(request, check: check, observed: state)
            }
            let observed = observe(actual, in: app)
            switch request.purpose {
            case .deferred:
                if actual != state.actualSource && match(actual, in: live) == nil { return observed }
            case .retry(_, let baseline):
                guard actual == baseline, state.actualSource == baseline else { return observed }
            case .correction(let baseline):
                guard actual == baseline, observed.pendingCorrection === request else { return observed }
            }
            return evaluate(app, observed: observed, resuming: request, focusCheck: check)
        case let .inputSourceChanged(source):
            let observed = observe(source, in: state.appKind, independent: true)
            guard source != state.actualSource, let completed = match(source, in: live),
                  completed.allowsLateCorrection, let context = state.appKind,
                  gate?.hasPendingContext != true,
                  let rule = deps.rule(context), rule.inputSource != source,
                  !observed.pendingSelections.contains(where: { $0.requestedSource == rule.inputSource }),
                  completed.expiresAt > deps.now()
            else { return observed }
            let correction = Request(context: context, purpose: .correction(baseline: source),
                                     expiresAt: completed.expiresAt, revision: revision)
            deps.enqueueLateCorrection(correction)
            return State(appKind: observed.appKind, inputSource: observed.inputSource,
                         inputSourceChangeReason: observed.inputSourceChangeReason, actualSource: observed.actualSource,
                         pendingSelections: observed.pendingSelections, pendingCorrection: correction)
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
        readActual: @escaping () -> Source?,
        observed: @escaping (Source) -> Void
    ) -> AnyPublisher<Source, Never> {
        tokens.compactMap { _ in readActual() }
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
