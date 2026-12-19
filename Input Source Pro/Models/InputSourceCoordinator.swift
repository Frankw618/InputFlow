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

    @Published private(set) var state: State?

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
        awaitingPage: { [weak self] in self?.applicationVM.waitingForBrowserSelection == true },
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
        watchCacheLifetime()
        // At launch the keyboard service may not yet have a usable identity.
        // The first valid notification or heartbeat starts with the live context.
        if let initial = InputSource.getCurrentInputSource() { watchState(initial) }
        inputSourceVM.inputSourceChangesPublisher
            .sink { [weak self] source in
                guard let self else { return }
                if self.state == nil { self.watchState(source) }
                else { self.actions.send(.inputSourceChanged(source)) }
            }
            .store(in: &subscriptions)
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

    private func watchState(_ source: InputSource) {
        let initial = State(appKind: nil, inputSource: source, inputSourceChangeReason: .system)
        state = initial
        // Promote the weak owner only while processing one action so the
        // subscription does not retain its collaborators after teardown.
        SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: initial,
            dependencies: { [weak self] in
                guard let self else { return nil }
                let decision = PreferencesVM.KeyboardDecision(self.preferencesVM)
                let inputSourceVM = self.inputSourceVM
                return SourceReconciliationCore.Dependencies(
                    readActual: { InputSource.getCurrentInputSource() },
                    sourcesReady: { decision.sourcesReady },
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
                        guard app.getBrowserInfo() == nil || !self.applicationVM.awaitingBrowserPage,
                              self.applicationVM.allowsHistory(for: app.getApp()) else { return }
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
                        self.applicationVM.observedExternalSourceChange()
                        self.contexts.externalChange(
                            source, in: owner, reading: self.applicationVM.awaitingBrowserPage,
                            focusRevision: self.applicationVM.browserFocusRevision,
                            confirmedPageFocus: self.applicationVM.confirmedBrowserPageFocus
                        )
                    },
                    enqueueLateCorrection: { self.actions.send(.resume($0)) },
                    selectionFocus: { self.applicationVM.selectionFocus($0) }
                )
            },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .map(Optional.some)
        .assign(to: &$state)

        // Invalidate delayed work at the edit boundary, even if the browser
        // needs an asynchronous refresh before publishing the revised context.
        applicationVM.pendingSelectionInvalidations
            .sink { [weak self] in self?.contexts.invalidate() }
            .store(in: &subscriptions)

        applicationVM.pageWillVerify
            .sink { [weak self] phase in
                self?.contexts.preparePage(phase, read: InputSource.getCurrentInputSource)
            }
            .store(in: &subscriptions)

        applicationVM.pageVerifications
            .sink { [weak self] in self?.contexts.pageVerified() }
            .store(in: &subscriptions)

        applicationVM.selectionContexts
            .sink { [weak self] update in
                guard let self else { return }
                self.contexts.receive(update.context, focusRevision: self.applicationVM.browserFocusRevision,
                                      interruptedHost: update.interruptedHost)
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

    func externalChange(_ source: Source, in owner: AppKind?, reading: Bool, focusRevision: UInt,
                        confirmedPageFocus: Bool = false) {
        guard let owner, owner.isSameAppOrWebsite(with: current, detectAddressBar: true) else { return }
        choice.externalChange(source, in: owner, reading: reading, focusRevision: focusRevision,
                              confirmedPageFocus: confirmedPageFocus)
    }

    func preparePage(_ phase: BrowserObservation.Verification, read: () -> Source?) {
        switch phase {
        case .publishing:
            if let source = read() { actions.send(.inputSourceChanged(source)) }
        case .leaving:
            // The reducer samples once with no history owner. If TIS fails,
            // the next valid reading still cannot be assigned to the old tab.
            clearContext()
        }
    }

    private func clearContext() {
        current = nil
        choice = .init()
        gate.invalidate()
        actions.send(.contextObserved(nil))
    }

    func receive(_ context: AppKind?, focusRevision: UInt, interruptedHost: NSRunningApplication? = nil) {
        guard let context else { clearContext(); return }
        let previous = current
        current = context
        let apply = choice.shouldApply(context, after: previous, focusRevision: focusRevision)
        let handoff = previous?.getBrowserInfo() != nil && context.getBrowserInfo() != nil &&
            previous?.getApp() == context.getApp()
        let reentry = interruptedHost != nil && previous?.getApp() == interruptedHost
        gate.submit(apply ? .appChanged(context, protectHandoff: handoff || reentry) :
            .contextObserved(context, pageHandoff: handoff))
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
        let confirmedPageFocus: Bool
    }

    private var beforeGap: AppKind?
    private var manual: Manual?
    private var needsRefresh = false

    mutating func invalidate() {
        self = .init()
        needsRefresh = true
    }

    mutating func externalChange(_ source: Source, in context: AppKind?, reading: Bool, focusRevision: UInt,
                                 confirmedPageFocus: Bool = false) {
        guard let context, context.getBrowserInfo() != nil, reading || context.isUnresolvedWebsite else { return }
        manual = Manual(context: context, source: source, focusRevision: focusRevision,
                        confirmedPageFocus: confirmedPageFocus)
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
        // A raw AX event alone cannot prove a transition away from a page
        // whose URL was never known. A verified window change calls invalidate().
        if let manual, let earlier = manual.context.getBrowserInfo(), let next = context.getBrowserInfo() {
            // A known page field can lead into a verified address bar even
            // while its URL is missing. A failed field read cannot prove that.
            let unknownPage = earlier.url == nil && !earlier.isFocusedOnAddressBar &&
                !(manual.confirmedPageFocus && next.isFocusedOnAddressBar)
            let sameField = earlier.isFocusedOnAddressBar == next.isFocusedOnAddressBar &&
                (earlier.isFocusedOnAddressBar || earlier.url == next.url)
            if unknownPage || sameField || manual.focusRevision == focusRevision { return false }
        }
        return needsRefresh || !context.isSameAppOrWebsite(with: beforeGap, detectAddressBar: true)
    }

    /// Only save history if both sides identify the same page. An ambiguous
    /// choice can suppress a delayed switch without becoming another site's history.
    mutating func verified(_ context: AppKind) -> Source? {
        guard !context.isUnresolvedWebsite else { return nil }
        defer { self = .init() }
        guard let manual, context.getId() != nil, context.getApp() == manual.context.getApp(),
              let previous = manual.context.getBrowserInfo(), !previous.isFocusedOnAddressBar,
              let url = previous.url, url == context.getBrowserInfo()?.url else { return nil }
        return manual.source
    }
}
