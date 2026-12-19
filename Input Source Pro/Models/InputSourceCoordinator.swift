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
    private let actualSources: SourceReconciliationCore.ActualSourceTracker<InputSource>
    private let cancelBag = CancelBag()
    private let actions = SourceReconciliationCore.SerializedActionRelay<Action>(
        onFault: { fault in
            NSLog("InputFlow: input-source action relay TERMINAL FAULT %@; subsequent actions rejected until restart", String(describing: fault))
        }
    )
    private lazy var automaticChanges = SourceReconciliationCore.AutomaticContextGate<AppKind>(
        now: { ProcessInfo.processInfo.systemUptime },
        schedule: { delay, action in
            let work = DispatchWorkItem { MainActor.assumeIsolated { action() } }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return AnyCancellable { work.cancel() }
        },
        observeDeferred: { [weak self] in _ = self?.actions.send(.contextObserved($0)) },
        beforeApplyingPending: { [weak self] in
            guard let self else { return }
            let actual = self.observeActual(InputSource.getCurrentInputSource())
            self.actions.send(.inputSourceChanged(actual))
        },
        apply: { [weak self] in _ = self?.actions.send(.appChanged($0)) }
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
        actualSources = .init(initial: initialSource)
        state = State(
            appKind: applicationVM.appKind,
            inputSource: initialSource,
            inputSourceChangeReason: .system
        )

        watchCacheLifetime()
        watchState()
    }

    private func watchCacheLifetime() {
        applicationVM.$appsDiff
            .sink { [weak self] appsDiff in
                appsDiff.removed
                    .compactMap { $0.bundleId() }
                    .forEach { self?.preferencesVM.removeKeyboardCacheFor(bundleId: $0) }
            }
            .store(in: cancelBag)

        Self.restorePolicyChanges(preferencesVM.$preferences
            .map(\.isRestorePreviouslyUsedInputSource).eraseToAnyPublisher())
            .sink { [weak self] restore in self?.preferencesVM.pruneKeyboardCache(globalRestore: restore) }
            .store(in: cancelBag)

        preferencesVM.runtimeRuleChanges
            .sink { [weak self] _ in self?.preferencesVM.pruneKeyboardCache() }
            .store(in: cancelBag)
    }

    static func restorePolicyChanges(_ values: AnyPublisher<Bool, Never>) -> AnyPublisher<Bool, Never> {
        values.removeDuplicates().dropFirst().eraseToAnyPublisher()
    }

    @discardableResult
    private func observeActual(_ source: InputSource) -> InputSource {
        actualSources.observe(source) { automaticChanges.cancelPending() }
    }

    private func watchState() {
        // Promote the weak owner only while processing one action so the
        // subscription does not retain its collaborators after teardown.
        SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: state,
            dependencies: { [weak self] in
                guard let self else { return nil }
                let preferencesVM = self.preferencesVM
                let inputSourceVM = self.inputSourceVM
                return SourceReconciliationCore.Dependencies(
                    readActual: { self.observeActual(InputSource.getCurrentInputSource()) },
                    rule: { app in
                        guard let status = preferencesVM.getAppAutoSwitchKeyboard(app) else { return nil }
                        return (status.inputSource, .appSpecified(status))
                    },
                    select: { source, app in
                        let accepted = inputSourceVM.select(inputSource: source, app: app?.getApp())
                        // Record what actually happened before another context
                        // arrives. Never substitute the requested source here.
                        self.observeActual(InputSource.getCurrentInputSource())
                        return accepted
                    },
                    cache: { app, source in preferencesVM.cacheKeyboardFor(app, keyboard: source) },
                    noChanges: .noChanges,
                    system: .system
                )
            },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .assign(to: &$state)

        applicationVM.$appKind
            .sink { [weak self] context in
                guard let self else { return }
                guard let context else {
                    self.automaticChanges.cancelPending()
                    self.actions.send(.contextObserved(nil))
                    return
                }
                self.automaticChanges.submit(context)
            }
            .store(in: cancelBag)

        inputSourceVM.inputSourceChangesPublisher
            .sink { [weak self] source in
                guard let self else { return }
                self.observeActual(source)
                self.actions.send(.inputSourceChanged(source))
            }
            .store(in: cancelBag)

        actions.send(.start)
    }
}
