import AppKit
import Combine
import CombineExt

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
    private let cancelBag = CancelBag()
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
            let actual = InputSource.getCurrentInputSource()
            self.actions.send(.inputSourceChanged(actual))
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
            bundleIdentifier: { $0.bundleId() },
            removeHistory: { [weak self] in self?.preferencesVM.removeKeyboardCacheFor(bundleId: $0) }
        ).store(in: cancelBag)

        Self.restorePolicyChanges(preferencesVM.$preferences
            .map(\.isRestorePreviouslyUsedInputSource).eraseToAnyPublisher())
            .sink { [weak self] restore in self?.preferencesVM.pruneKeyboardCache(globalRestore: restore) }
            .store(in: cancelBag)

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
                    select: { source, expected, app, correction in
                        inputSourceVM.select(
                            inputSource: source, app: app.getApp(), expected: expected,
                            authorizeSelection: correction.map { request in
                                {
                                    self.applicationVM.stillFocused(app) &&
                                        request.allowsSelection(actual: InputSource.getCurrentInputSource(),
                                                                at: ProcessInfo.processInfo.systemUptime)
                                }
                            },
                            onSelectionAttempt: { self.automaticChanges.recordSelectionAttempt() }
                        )
                    },
                    cache: { app, source in
                        Self.cacheObservedSource(
                            context: app, source: source,
                            isTerminated: { $0.getApp().isTerminated },
                            write: { decision.remember($1, for: $0) }
                        )
                    },
                    noChanges: .noChanges,
                    system: .system,
                    shouldDeferSelection: { context, changed in
                        self.automaticChanges.deferSelectionIfNeeded(.deferredContext(context), externalChangeDuringEvaluation: changed)
                    },
                    didFinishContext: { self.automaticChanges.cancelPending() },
                    didObserveExternalChange: { self.automaticChanges.cancelPending() },
                    enqueueLateCorrection: { self.actions.send(.correctLateSelection($0)) },
                    enqueueRetry: { self.automaticChanges.retryOnce(.retryRejected($0)) },
                    hasCurrentFocus: { self.applicationVM.stillFocused($0) },
                    hasPendingAutomaticSelection: { self.automaticChanges.hasPendingContext },
                    shouldDeferLateCorrection: {
                        self.automaticChanges.deferSelectionIfNeeded(.correctLateSelection($0))
                    }
                )
            },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .assign(to: &$state)

        // Invalidate delayed work at the edit boundary, even if the browser
        // needs an asynchronous refresh before publishing the revised context.
        applicationVM.pendingSelectionInvalidations
            .sink { [weak self] in self?.automaticChanges.cancelPending() }
            .store(in: cancelBag)

        applicationVM.pageVerifications
            .sink { [weak self] in self?.automaticChanges.pageVerified() }
            .store(in: cancelBag)

        applicationVM.$appKind
            .sink { [weak self] context in
                guard let self else { return }
                self.automaticChanges.cancelPending()
                guard let context else {
                    self.actions.send(.contextObserved(nil))
                    return
                }
                self.automaticChanges.submit(.appChanged(context))
            }
            .store(in: cancelBag)

        inputSourceVM.inputSourceChangesPublisher
            .sink { [weak self] source in
                guard let self else { return }
                self.actions.send(.inputSourceChanged(source))
            }
            .store(in: cancelBag)

        actions.send(.start)
    }
}
