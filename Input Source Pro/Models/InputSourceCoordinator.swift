import AppKit
import Combine

/// Owns automatic input-source switching independently of any UI.
@MainActor
final class InputSourceCoordinator {
    enum ChangeReason {
        case noChanges
        case system
        case appSpecified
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
                        decision.selection(for: app).map { ($0, .appSpecified) }
                    },
                    select: { source, expected, app, authorize in
                        inputSourceVM.select(
                            inputSource: source, app: app.getApp(), expected: expected,
                            authorizeSelection: authorize,
                            onSelectionAttempt: { self.automaticChanges.recordSelectionAttempt() }
                        )
                    },
                    noChanges: .noChanges,
                    system: .system,
                    gate: self.automaticChanges,
                    didObserveExternalChange: { _, owner in
                        self.applicationVM.observedExternalSourceChange()
                        self.contexts.externalChange(
                            in: owner, reading: self.applicationVM.awaitingBrowserPage,
                            focusRevision: self.applicationVM.browserFocusRevision,
                            confirmedPageFocus: self.applicationVM.confirmedBrowserPageFocus
                        )
                    },
                    enqueueLateCorrection: { self.actions.send(.resume($0)) },
                    selectionFocus: { self.applicationVM.selectionFocus($0) },
                    observedOwner: { self.applicationVM.observedSourceOwner($0) }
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
    private var choice = BrowserChoice()

    init(gate: SourceReconciliationCore.AutomaticContextGate<Action>,
         actions: SourceReconciliationCore.SerializedActionRelay<Action>) {
        self.gate = gate
        self.actions = actions
    }

    func invalidate() {
        gate.invalidate()
        choice.invalidate()
    }

    func externalChange(in owner: AppKind?, reading: Bool, focusRevision: UInt,
                        confirmedPageFocus: Bool = false) {
        guard let owner, owner.isSameAppOrWebsite(with: current, detectAddressBar: true) else { return }
        choice.externalChange(in: owner, reading: reading, focusRevision: focusRevision,
                              confirmedPageFocus: confirmedPageFocus)
    }

    func preparePage(_ phase: BrowserObservation.Verification, read: () -> Source?) {
        switch phase {
        case .publishing:
            if let source = read() { actions.send(.inputSourceChanged(source)) }
        case .leaving:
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
        if let current { choice.verified(current) }
        gate.pageVerified()
    }
}

/// An unreadable page is not a new visit. Keep only the last verified context
/// across a gap and never reapply defaults over a choice made during that gap.
@MainActor
struct BrowserChoice {
    private struct Manual {
        let context: AppKind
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

    mutating func externalChange(in context: AppKind?, reading: Bool, focusRevision: UInt,
                                 confirmedPageFocus: Bool = false) {
        guard let context, context.getBrowserInfo() != nil, reading || context.isUnresolvedWebsite else { return }
        manual = Manual(context: context, focusRevision: focusRevision,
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

    /// Suppress a delayed default only until the page has been identified.
    mutating func verified(_ context: AppKind) {
        if !context.isUnresolvedWebsite { self = .init() }
    }
}
