import AppKit
import AXSwift
import Combine
import CombineExt

@MainActor
final class ApplicationVM: ObservableObject {
    @Published private(set) var appKind: AppKind? = nil
    @Published private(set) var appsDiff: AppsDiff<NSRunningApplication> = .empty

    private let cancelBag = CancelBag()
    let preferencesVM: PreferencesVM

    struct SwitchingPreferences: Equatable {
        let defaultKeyboardID: String
        let addressKeyboardID: String
        let restoresPreviousKeyboard: Bool

        init(_ preferences: Preferences) {
            defaultKeyboardID = preferences.systemWideDefaultKeyboardId
            addressKeyboardID = preferences.browserAddressDefaultKeyboardId
            restoresPreviousKeyboard = preferences.isRestorePreviouslyUsedInputSource
        }
    }

    private typealias Panel = FloatingApplicationObserver<NSRunningApplication>
    private struct Configuration: Equatable {
        let active: Bool
        let usesAX: Bool
        let generation: UInt
    }

    private struct Target: Equatable {
        let app: NSRunningApplication
        let browser: Browser?
    }

    private enum Trigger {
        case workspace, rules, independent(InputSourceVM.Trigger), retry(Int)
        case panel(Panel.Change)
    }

    private let verifiedPage = PassthroughSubject<Void, Never>()
    var pageVerifications: AnyPublisher<Void, Never> { verifiedPage.eraseToAnyPublisher() }
    var awaitingBrowserPage: Bool { browser.isReading }
    private let invalidation = PassthroughSubject<Void, Never>()
    var pendingSelectionInvalidations: AnyPublisher<Void, Never> { invalidation.eraseToAnyPublisher() }
    private let ordinary = PassthroughSubject<AppKind?, Never>()
    private let forced = PassthroughSubject<AppKind?, Never>()
    private let repairs = PassthroughSubject<NSRunningApplication, Never>()
    private let retries = PassthroughSubject<Trigger, Never>()
    private let browser = BrowserObservation()
    private var session = FocusSession<NSRunningApplication, UIElement>()
    private var recheck: AnyCancellable?
    private var health = PanelHealth<NSRunningApplication>()
    private var confirmedPanel: NSRunningApplication?
    private var refreshPage = false
    private var forcePublication = false
    private var suspensions = Set<String>()
    private let lifecycle = CurrentValueSubject<UInt, Never>(0)

    init(preferencesVM: PreferencesVM, triggers: AnyPublisher<InputSourceVM.Trigger, Never>) {
        self.preferencesVM = preferencesVM
        AppsDiff<NSRunningApplication>.publisher().assign(to: &$appsDiff)
        watchSession()
        watchContextChanges(triggers)
    }

    private func watchSession() {
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        if info?[kCGSessionOnConsoleKey as String] as? Bool == false ||
           info?[kCGSessionLoginDoneKey as String] as? Bool == false { suspensions.insert("session") }
        let workspace = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, String, Bool)] = [
            (NSWorkspace.willSleepNotification, "sleep", true),
            (NSWorkspace.didWakeNotification, "sleep", false),
            (NSWorkspace.sessionDidResignActiveNotification, "session", true),
            (NSWorkspace.sessionDidBecomeActiveNotification, "session", false),
        ]
        for (event, reason, suspended) in events {
            workspace.publisher(for: event).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    if suspended { self.suspensions.insert(reason) } else { self.suspensions.remove(reason) }
                    self.lifecycle.send(self.lifecycle.value &+ 1)
                }
                .store(in: cancelBag)
        }
    }

    private func watchContextChanges(_ triggers: AnyPublisher<InputSourceVM.Trigger, Never>) {
        ApplicationObservation.contexts(
            observations: ordinary.eraseToAnyPublisher(), forcedRefreshes: forced.eraseToAnyPublisher(),
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        )
        .sink { [weak self] context in
            if let context {
                InputSourceDiagnostics.record(
                    "application.observed bundle=\(context.getApp().bundleIdentifier ?? "unknown") pid=\(context.getApp().processIdentifier) addressBar=\(context.getBrowserInfo()?.isFocusedOnAddressBar == true) unresolvedWebsite=\(context.isUnresolvedWebsite)"
                )
            } else {
                InputSourceDiagnostics.record("application.observed none")
            }
            self?.appKind = context
        }
        .store(in: cancelBag)

        let configurations = Publishers.CombineLatest3(
            preferencesVM.$preferences.map(\.isEnhancedModeEnabled).removeDuplicates(),
            preferencesVM.permissionsVM.$isAccessibilityEnabled,
            lifecycle
        )
        .receive(on: DispatchQueue.main)
        .map { [weak self] enabled, trusted, revision in
            Configuration(active: self?.suspensions.isEmpty == true, usesAX: enabled && trusted, generation: revision)
        }
        .eraseToAnyPublisher()

        ApplicationObservation.updates(
            configurations: configurations,
            events: { [weak self] config -> AnyPublisher<Trigger, Never> in
                guard let self else { return Empty().eraseToAnyPublisher() }
                return self.events(config, triggers: triggers)
            },
            currentApplication: { [weak self] in self?.resolve($0, event: $1) },
            refreshExisting: { [weak self] target in
                guard let self else { return }
                if target.browser != nil {
                    if self.refreshPage { self.browser.refresh() }
                } else if self.forcePublication {
                    self.publish(.normal(app: target.app))
                }
            },
            observe: { [weak self] target, _ -> AnyPublisher<AppKind, Never> in
                guard let self else { return Empty().eraseToAnyPublisher() }
                guard let browser = target.browser else { return Just(.normal(app: target.app)).eraseToAnyPublisher() }
                return self.browser.observe(target.app, browser: browser, preferences: self.preferencesVM)
            }
        )
        .sink { [weak self] in self?.publish($0) }
        .store(in: cancelBag)
    }

    private func publish(_ context: AppKind?) {
        let subject = forcePublication ? forced : ordinary
        forcePublication = false
        subject.send(context)
        // Even an unchanged result can release work that was held during AX reads.
        if context?.getBrowserInfo() != nil && !browser.isReading { verifiedPage.send(()) }
    }

    private func events(_ config: Configuration, triggers: AnyPublisher<InputSourceVM.Trigger, Never>)
        -> AnyPublisher<Trigger, Never> {
        recheck = nil
        health = .init()
        guard config.active else { return Empty().eraseToAnyPublisher() }
        let workspace = NSWorkspace.shared.notificationCenter
        let activation = workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: DispatchQueue.main).map { _ in Trigger.workspace }
        let preferences = preferencesVM.$preferences
            .map { value in
                SwitchConfiguration(preferences: SwitchingPreferences(value),
                                    browsers: Set(Browser.allCases.filter { value[$0] }))
            }
            .removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .map { _ in Trigger.rules }
        let rules = preferencesVM.runtimeRuleChanges.map { Trigger.rules }
        let common = activation.merge(with: rules, preferences, retries).eraseToAnyPublisher()
        guard config.usesAX else { return common }
        AXUIElementSetMessagingTimeout(systemWideElement.element, 0.1)
        let panels = $appsDiff.map { diff in
            diff.all.filter { NSApplication.isFloatingApp($0.bundleIdentifier) }
        }.removeDuplicates()
        let changes = ApplicationObservation.floatingWindowChanges(
            applications: panels.map(Array.init).eraseToAnyPublisher(),
            bundleIdentifier: { $0.bundleIdentifier },
            repairs: repairs.eraseToAnyPublisher(),
            settled: { [weak self] app, notification in
                guard let self else { return true }
                return self.confirmedPanel == app ||
                    (notification == .uiElementDestroyed && self.session.owner != app)
            },
            observe: { app, notifications in
                app.watchAX(notifications, [.application, .window])
                    .map { $0.notification }.eraseToAnyPublisher()
            }
        )
        let independent = ApplicationObservation.independentChanges(
            triggers: triggers, enabled: panels.map { !$0.isEmpty }.eraseToAnyPublisher()
        ).map(Trigger.independent)
        return common.merge(with: changes.map(Trigger.panel), independent).eraseToAnyPublisher()
    }

    private struct SwitchConfiguration: Equatable {
        let preferences: SwitchingPreferences
        let browsers: Set<Browser>
    }

    private func resolve(_ config: Configuration, event: Trigger?) -> Target? {
        confirmedPanel = nil
        refreshPage = false
        if event == nil { forcePublication = false }
        guard config.active, suspensions.isEmpty else {
            session = .init()
            return nil
        }
        let previous = session.owner
        let wasPanel = NSApplication.isFloatingApp(previous?.bundleIdentifier)
        var checkingPanel = wasPanel
        switch event {
        case .rules:
            // Always revoke the old revision before publishing its replacement,
            // independent of Combine's subscription order.
            invalidation.send(())
            forcePublication = true
            refreshPage = true
        case .workspace, nil:
            refreshPage = true
        case .panel(let change):
            checkingPanel = true
            if case let .event(app, notification) = change {
                health.receivedEvent(from: app)
                InputSourceDiagnostics.record("application.floatingEvent bundle=\(app.bundleIdentifier ?? "unknown") notification=\(notification.rawValue)")
            }
        case .independent:
            // Lost application notifications can leave only the focused UI
            // element pointing at the new panel during handoff.
            checkingPanel = true
        case .retry: break
        }
        let usesAX = config.usesAX && preferencesVM.permissionsVM.isAccessibilityEnabled &&
            preferencesVM.preferences.isEnhancedModeEnabled
        let (decision, window) = usesAX
            ? FocusResolver.system(checkingPanel: checkingPanel, previous: previous)
            : (.confirmed(NSWorkspace.shared.frontmostApplication), nil)
        let owner: NSRunningApplication?
        switch decision {
        case .permissionLost:
            preferencesVM.permissionsVM.refresh()
            owner = NSWorkspace.shared.frontmostApplication
        case .pending:
            let step: Int
            if case .retry(let n) = event { step = n } else { step = 0 }
            // Panel events own their confirmation schedule. Idle heartbeats
            // never create another burst on a persistently unavailable host.
            let needsRecheck: Bool
            switch event {
            case .panel(.event), .panel(.check), .independent(.heartbeat): needsRecheck = false
            default: needsRecheck = true
            }
            if needsRecheck && step < 3 && recheck == nil {
                recheck = AXObservationRetry.scheduleOnMain(after: [0.08, 0.12, 0.20][step]) { [weak self] in
                    self?.recheck = nil
                    self?.retries.send(.retry(step + 1))
                }
            }
            if case .rules = event {
                // Never reapply a new rule to an unconfirmed stale owner.
                session = .init()
                return nil
            }
            let host = NSWorkspace.shared.frontmostApplication
            if let previous, !previous.isTerminated {
                // Missing AX data alone cannot certify a panel exit. Ordinary
                // workspace activation still works when AX remains unavailable.
                if wasPanel || previous == host || step < 3 { return target(previous, usesAX: usesAX) }
            }
            guard !checkingPanel || step == 3 else { return nil }
            owner = host
        case .confirmed(let resolved):
            recheck = nil
            owner = resolved
            if case .independent = event,
               let panel = health.independent(previous: previous, current: owner,
                                              isPanel: { NSApplication.isFloatingApp($0.bundleIdentifier) }),
               !panel.isTerminated {
                InputSourceDiagnostics.record("focus.repair pid=\(panel.processIdentifier)")
                repairs.send(panel)
            }
        }
        if session.accept(owner, window: window) {
            confirmedPanel = wasPanel ? previous : owner
            if previous == owner { forcePublication = true }
        }
        guard let owner, !owner.isTerminated else { return nil }
        return target(owner, usesAX: usesAX)
    }

    /// Delayed retries must still belong to the same page, owner and panel.
    func stillFocused(_ context: AppKind) -> Bool {
        let app = context.getApp()
        guard suspensions.isEmpty, !app.isTerminated,
              context.isSameAppOrWebsite(with: appKind, detectAddressBar: true) else { return false }
        guard preferencesVM.preferences.isEnhancedModeEnabled,
              preferencesVM.permissionsVM.isAccessibilityEnabled else {
            return context.getBrowserInfo() == nil && !NSApplication.isSpotlightApp(app.bundleIdentifier)
                && app == NSWorkspace.shared.frontmostApplication
        }
        let (decision, window) = FocusResolver.system(checkingPanel: true, previous: session.owner)
        guard case let .confirmed(owner) = decision, owner == app else { return false }
        var check = session
        return !check.accept(owner, window: window)
    }

    private func target(_ app: NSRunningApplication, usesAX: Bool) -> Target {
        let candidate = app.bundleIdentifier.flatMap(Browser.init(rawValue:))
        let browser = candidate.flatMap { usesAX && preferencesVM.preferences[$0] ? $0 : nil }
        return Target(app: app, browser: browser)
    }
}
