import AppKit
import Combine

/// Owns automatic input-source switching independently of any UI.
@MainActor
final class InputSourceCoordinator {
    enum ChangeReason {
        case noChanges
        case system
        case appSpecified(PreferencesVM.AppAutoSwitchKeyboardStatus)
    }

    typealias State = SourceReconciliationCore.Snapshot<AppKind, InputSource, ChangeReason>
    typealias Action = SourceReconciliationCore.Action<AppKind, InputSource>

    @Published private(set) var state: State

    private let applicationVM: ApplicationVM
    private let preferencesVM: PreferencesVM
    private let inputSourceVM: InputSourceVM
    private var subscriptions = Set<AnyCancellable>()
    private lazy var contexts = ContextSelection(gate: automaticChanges, actions: actions)
    private let actions = SourceReconciliationCore.SerializedActionRelay<Action>(
        onFault: { fault in
            NSLog("InputFlow: input-source action relay TERMINAL FAULT %@; subsequent actions rejected until restart", String(describing: fault))
        }
    )
    private lazy var automaticChanges = SourceReconciliationCore.AutomaticContextGate<Action>(
        now: { ProcessInfo.processInfo.systemUptime },
        schedule: { delay, action in
            let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return AnyCancellable { work.cancel() }
        },
        awaitingPage: { [weak self] in self?.applicationVM.awaitingBrowserPage == true },
        beforeApplyingPending: { [weak self] in
            guard let self else { return }
            self.observeCurrentSource()
        },
        apply: { [weak self] in _ = self?.actions.send($0) }
    )

    init(
        preferencesVM: PreferencesVM,
        applicationVM: ApplicationVM,
        inputSourceVM: InputSourceVM
    ) {
        self.preferencesVM = preferencesVM
        self.applicationVM = applicationVM
        self.inputSourceVM = inputSourceVM
        let initialSource = InputSource.getCurrentInputSource()
        state = State(
            appKind: applicationVM.appKind,
            inputSource: initialSource,
            inputSourceChangeReason: .system
        )

        watchCacheLifetime()
        watchState()
    }

    private func watchCacheLifetime() {
        Self.connectHistoryLifetime(
            changes: applicationVM.$appsDiff.eraseToAnyPublisher(),
            bundleIdentifier: { $0.bundleIdentifier },
            removeHistory: { [weak self] in self?.preferencesVM.removeKeyboardCacheFor(bundleId: $0) }
        ).store(in: &subscriptions)

        Self.restorePolicyChanges(preferencesVM.$preferences
            .map(\.isRestorePreviouslyUsedInputSource).eraseToAnyPublisher())
            .sink { [weak self] restore in self?.preferencesVM.pruneKeyboardCache(globalRestore: restore) }
            .store(in: &subscriptions)

    }

    static func restorePolicyChanges(_ values: AnyPublisher<Bool, Never>) -> AnyPublisher<Bool, Never> {
        values.removeDuplicates().dropFirst().eraseToAnyPublisher()
    }

    static func connectHistoryLifetime<Application: Hashable>(
        changes: AnyPublisher<AppsDiff<Application>, Never>,
        bundleIdentifier: @escaping (Application) -> String?,
        removeHistory: @escaping (String) -> Void
    ) -> AnyCancellable {
        changes.sink { diff in
            diff.exitedBundleIDs(bundleIdentifier: bundleIdentifier).forEach(removeHistory)
        }
    }

    static func cacheObservedSource<Context, Source>(
        context: Context, source: Source,
        isTerminated: (Context) -> Bool,
        write: (Context, Source) -> Void
    ) {
        // Lifecycle cleanup can precede a queued source/context observation.
        // Skip the whole policy: it may remove history as well as save it, and
        // an old instance must not alter a surviving/restarted instance's data.
        guard !isTerminated(context) else { return }
        write(context, source)
    }

    private func observeCurrentSource() {
        let source = InputSource.getCurrentInputSource()
        guard !source.id.isEmpty else { return }
        actions.send(.inputSourceChanged(source))
    }

    private func watchState() {
        // Promote the weak owner only while processing one action so the
        // subscription does not retain its collaborators after teardown.
        SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: state,
            dependencies: { [weak self] in
                guard let self else { return nil }
                let decision = PreferencesVM.KeyboardDecision(self.preferencesVM)
                let inputSourceVM = self.inputSourceVM
                return SourceReconciliationCore.Dependencies(
                    readActual: { InputSource.getCurrentInputSource() },
                    rule: { app in
                        guard let status = decision.selection(for: app) else { return nil }
                        return (status.inputSource, .appSpecified(status))
                    },
                    select: { source, expected, app, authorize in
                        inputSourceVM.select(
                            inputSource: source, app: app.getApp(), expected: expected,
                            authorizeSelection: authorize,
                            onSelectionAttempt: { self.automaticChanges.recordSelectionAttempt() }
                        )
                    },
                    cache: { app, source in
                        // The previous tab can be stale while AX is reading.
                        guard app.getBrowserInfo() == nil || !self.applicationVM.awaitingBrowserPage else { return }
                        Self.cacheObservedSource(
                            context: app, source: source,
                            isTerminated: { $0.getApp().isTerminated },
                            write: { decision.remember($1, for: $0) }
                        )
                    },
                    noChanges: .noChanges,
                    system: .system,
                    gate: self.automaticChanges,
                    didObserveExternalChange: { source, owner in
                        self.contexts.externalChange(source, in: owner, reading: self.applicationVM.awaitingBrowserPage,
                                                     focusRevision: self.applicationVM.browserFocusRevision)
                    },
                    enqueueLateCorrection: { self.actions.send(.resume($0)) },
                    selectionFocus: { self.applicationVM.selectionFocus($0) }
                )
            },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .assign(to: &$state)

        // Invalidate delayed work at the edit boundary, even if the browser
        // needs an asynchronous refresh before publishing the revised context.
        applicationVM.pendingSelectionInvalidations
            .sink { [weak self] in self?.contexts.invalidate() }
            .store(in: &subscriptions)

        applicationVM.pageWillVerify
            .sink { [weak self] in
                self?.observeCurrentSource()
            }
            .store(in: &subscriptions)

        applicationVM.pageVerifications
            .sink { [weak self] in self?.contexts.pageVerified() }
            .store(in: &subscriptions)

        applicationVM.$appKind
            .sink { [weak self] context in
                guard let self else { return }
                self.contexts.receive(context, focusRevision: self.applicationVM.browserFocusRevision)
            }
            .store(in: &subscriptions)

        inputSourceVM.inputSourceChangesPublisher
            .sink { [weak self] source in
                guard let self else { return }
                self.actions.send(.inputSourceChanged(source))
            }
            .store(in: &subscriptions)

        actions.send(.start)
    }
}

/// Publishes context edges and releases page-held work in the same order
/// whether a page was new, unchanged, unresolved or explicitly refreshed.
@MainActor
final class ContextSelection<Source: Equatable> {
    typealias Action = SourceReconciliationCore.Action<AppKind, Source>
    private let gate: SourceReconciliationCore.AutomaticContextGate<Action>
    private let actions: SourceReconciliationCore.SerializedActionRelay<Action>
    private var current: AppKind?
    private var choice = BrowserChoice<Source>()

    init(gate: SourceReconciliationCore.AutomaticContextGate<Action>,
         actions: SourceReconciliationCore.SerializedActionRelay<Action>) {
        self.gate = gate
        self.actions = actions
    }

    func invalidate() {
        gate.invalidate()
        choice.invalidate()
    }

    func externalChange(_ source: Source, in owner: AppKind?, reading: Bool, focusRevision: UInt) {
        guard let owner, owner.isSameAppOrWebsite(with: current, detectAddressBar: true) else { return }
        choice.externalChange(source, in: owner, reading: reading, focusRevision: focusRevision)
    }

    func receive(_ context: AppKind?, focusRevision: UInt) {
        let previous = current
        current = context
        guard let context else {
            choice = .init()
            gate.invalidate()
            actions.send(.contextObserved(nil))
            return
        }
        let apply = choice.shouldApply(context, after: previous, focusRevision: focusRevision)
        gate.submit(apply ? .appChanged(context) : .contextObserved(context))
    }

    func pageVerified() {
        if let current, let source = choice.verified(current) {
            actions.send(.verifiedManualChoice(current, source))
        }
        gate.pageVerified()
    }
}

/// An unreadable page is not a new visit. Keep only the last verified context
/// across a gap and never reapply defaults over a choice made during that gap.
@MainActor
struct BrowserChoice<Source> {
    private struct Manual {
        let context: AppKind
        let source: Source
        let focusRevision: UInt
    }

    private var beforeGap: AppKind?
    private var manual: Manual?
    private var needsRefresh = false

    mutating func invalidate() {
        self = .init()
        needsRefresh = true
    }

    mutating func externalChange(_ source: Source, in context: AppKind?, reading: Bool, focusRevision: UInt) {
        guard let context, context.getBrowserInfo() != nil, reading || context.isUnresolvedWebsite else { return }
        manual = Manual(context: context, source: source, focusRevision: focusRevision)
    }

    mutating func shouldApply(_ context: AppKind, after previous: AppKind?, focusRevision: UInt) -> Bool {
        guard context.getBrowserInfo() != nil, let previous, previous.getBrowserInfo() != nil,
              previous.getApp() == context.getApp() else {
            self = .init()
            return !context.isUnresolvedWebsite
        }
        if context.isUnresolvedWebsite {
            if !needsRefresh && !previous.isUnresolvedWebsite { beforeGap = previous }
            return false
        }
        if let manual, manual.focusRevision == focusRevision ||
            context.isSameAppOrWebsite(with: manual.context, detectAddressBar: true) {
            return false
        }
        return needsRefresh || !context.isSameAppOrWebsite(with: beforeGap, detectAddressBar: true)
    }

    /// Only save history if both sides identify the same page. An ambiguous
    /// choice can suppress a delayed switch without becoming another site's history.
    mutating func verified(_ context: AppKind) -> Source? {
        guard !context.isUnresolvedWebsite else { return nil }
        defer { self = .init() }
        guard let manual, context.getId() != nil,
              context.isSameAppOrWebsite(with: manual.context, detectAddressBar: true) else { return nil }
        return manual.source
    }
}
