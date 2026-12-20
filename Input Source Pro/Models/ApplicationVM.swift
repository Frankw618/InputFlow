import AppKit
import AXSwift
import Combine

@MainActor
final class ApplicationVM: ObservableObject {
    private(set) var appKind: AppKind?
    typealias SelectionContext = (context: AppKind?, interruptedHost: NSRunningApplication?)
    private let switching = PassthroughSubject<SelectionContext, Never>()
    var selectionContexts: AnyPublisher<SelectionContext, Never> {
        // Late subscribers need current metadata, never a previous edge's protection.
        switching.prepend((appKind, nil)).eraseToAnyPublisher()
    }

    private var subscriptions = Set<AnyCancellable>()
    let preferencesVM: PreferencesVM

    struct SwitchingPreferences: Equatable {
        let defaultKeyboardID: String
        let addressKeyboardID: String
        let browsers: Set<Browser>

        init(_ preferences: Preferences) {
            defaultKeyboardID = preferences.systemWideDefaultKeyboardId
            addressKeyboardID = preferences.browserAddressDefaultKeyboardId
            browsers = Set(Browser.allCases.filter { preferences[$0] })
        }

        func affectsFocus(comparedWith previous: Self, browser: Browser?, addressBar: Bool) -> Bool {
            if defaultKeyboardID != previous.defaultKeyboardID { return true }
            guard let browser else { return false }
            let enabled = browsers.contains(browser)
            if enabled != previous.browsers.contains(browser) { return true }
            return enabled && addressBar && addressKeyboardID != previous.addressKeyboardID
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
        case workspace(NSRunningApplication?), rules, independent(InputSourceVM.Trigger), retry(Int)
        case panel(Panel.Change)
        case panelExit
    }

    private let verifiedPage = PassthroughSubject<Void, Never>()
    var pageVerifications: AnyPublisher<Void, Never> { verifiedPage.eraseToAnyPublisher() }
    var awaitingBrowserPage: Bool { browser.hasUnverifiedPage }
    var waitingForBrowserSelection: Bool { browser.isReading }
    var confirmedBrowserPageFocus: Bool { browser.confirmedPageFocus }
    var browserFocusRevision: UInt { browser.focusRevision }
    var pageWillVerify: AnyPublisher<BrowserObservation.Verification, Never> { browser.willVerify }
    private let invalidation = PassthroughSubject<Void, Never>()
    var pendingSelectionInvalidations: AnyPublisher<Void, Never> { invalidation.eraseToAnyPublisher() }
    private let ordinary = PassthroughSubject<AppKind?, Never>()
    private let forced = PassthroughSubject<AppKind?, Never>()
    private let repairs = PassthroughSubject<NSRunningApplication, Never>()
    private let retries = PassthroughSubject<Trigger, Never>()
    private let browser = BrowserObservation()
    private let windowReader = LatestLookup<PanelProbe, PanelVisibility?>(
        label: "com.frank.InputFlow.panel-visibility", read: { $0.read() }
    )
    private lazy var panelExit = PanelExitObserver<NSRunningApplication, UIElement>(
        focus: FocusResolver.panelFocus,
        // Recheck all windows of this PID at the synchronous authority
        // boundary. Another visible window can appear after the worker read.
        liveWindows: { panel in
            panel.isTerminated ? nil : PanelWindowSnapshot.read(pid: panel.processIdentifier)
        },
        source: { InputSource.getCurrentInputSource()?.persistentIdentifier },
        scan: { [windowReader] panel, host, receive in
            windowReader.submit(PanelProbe(panel: panel.processIdentifier, host: host.processIdentifier), receive: receive)
        },
        cancelScan: { [windowReader] in windowReader.cancel() },
        offer: { [weak self] in self?.retries.send(.panelExit) }
    )
    private var session = FocusSession<NSRunningApplication, UIElement>()
    private var recheck: AnyCancellable?
    private var departure = PanelDeparture<NSRunningApplication>()
    private var health = PanelHealth<NSRunningApplication>()
    private var confirmedPanel: NSRunningApplication?
    private var refreshPage = false
    private var forcePublication = false
    private var suspensions = Set<String>()
    private let lifecycle = CurrentValueSubject<UInt, Never>(0)

    init(preferencesVM: PreferencesVM, triggers: AnyPublisher<InputSourceVM.Trigger, Never>) {
        self.preferencesVM = preferencesVM
        watchSession()
        watchContextChanges(triggers)
    }

    func observedExternalSourceChange() {
        panelExit.sourceChanged()
    }

    /// A TIS notification may arrive before the workspace event. A different
    /// frontmost application is only a candidate until its own focus is verified.
    /// Never manufacture a site or transfer a nonactivating panel's choice.
    func observedSourceOwner(_ published: AppKind) -> AppKind? {
        let previous = published.getApp()
        guard suspensions.isEmpty else { return nil }
        if NSApplication.isFloatingApp(previous.bundleIdentifier) { return published }
        guard let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated else { return nil }
        guard previous != front else { return published }
        guard !NSApplication.isFloatingApp(front.bundleIdentifier),
              target(front, usesAX: preferencesVM.permissionsVM.isAccessibilityEnabled).browser == nil
        else { return nil }
        return .normal(app: front)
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
                .store(in: &subscriptions)
        }
    }

    private func watchContextChanges(_ triggers: AnyPublisher<InputSourceVM.Trigger, Never>) {
        ApplicationObservation.contexts(
            observations: ordinary.eraseToAnyPublisher(), forcedRefreshes: forced.eraseToAnyPublisher(),
            recordLatest: { [weak self] in self?.appKind = $0 },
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
            guard let self else { return }
            let interruptedHost = self.departure.takeInterruptedHost(entering: context?.getApp())
            self.switching.send((context, interruptedHost))
        }
        .store(in: &subscriptions)

        let configurations = preferencesVM.permissionsVM.$isAccessibilityEnabled
            .combineLatest(lifecycle)
            .handleEvents(receiveOutput: { [weak self] _ in
                self?.panelExit.invalidate()
                self?.invalidation.send(())
            })
            .receive(on: DispatchQueue.main)
            .map { [weak self] trusted, revision in
                Configuration(active: self?.suspensions.isEmpty == true, usesAX: trusted, generation: revision)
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
                return self.browser.observe(
                    target.app, browser: browser, preferences: self.preferencesVM,
                    verifyOwner: { [weak self] in self?.ownerAuthorization(target.app) ?? .revoked },
                    windowReplaced: { [weak self] in
                        self?.invalidation.send(())
                        self?.forcePublication = true
                    }
                )
            }
        )
        .sink { [weak self] in self?.publish($0) }
        .store(in: &subscriptions)
    }

    private func publish(_ context: AppKind?) {
        let subject = forcePublication ? forced : ordinary
        forcePublication = false
        subject.send(context)
        // Even an unchanged result can release work that was held during AX reads.
        if context?.getBrowserInfo() != nil && !awaitingBrowserPage { verifiedPage.send(()) }
    }

    private func events(_ config: Configuration, triggers: AnyPublisher<InputSourceVM.Trigger, Never>)
        -> AnyPublisher<Trigger, Never> {
        recheck = nil
        panelExit.cancel()
        health = .init()
        guard config.active else { return Empty().eraseToAnyPublisher() }
        let workspace = NSWorkspace.shared.notificationCenter
        let activation = workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .merge(with: workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification))
            .receive(on: DispatchQueue.main).map { notification in
                Trigger.workspace(notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
            }
        var previous: SwitchingPreferences?
        let preferences = preferencesVM.$preferences
            .map(SwitchingPreferences.init)
            .removeDuplicates()
            .filter { [weak self] next in
                defer { previous = next }
                guard let self, let previous else { return false }
                let activeBrowser = config.usesAX ? self.session.owner?.bundleIdentifier.flatMap(Browser.init) : nil
                return next.affectsFocus(comparedWith: previous, browser: activeBrowser,
                                         addressBar: self.appKind?.getBrowserInfo()?.isFocusedOnAddressBar == true ||
                                            self.awaitingBrowserPage)
            }
            .handleEvents(receiveOutput: { [weak self] _ in
                self?.panelExit.invalidate()
                self?.invalidation.send(())
            })
            .receive(on: DispatchQueue.main)
            .map { _ in Trigger.rules }
        let rules = preferencesVM.runtimeRuleChanges.map { Trigger.rules }
        let common = activation.merge(with: rules, preferences, retries).eraseToAnyPublisher()
        guard config.usesAX else { return common }
        let panels = NSWorkspace.shared.publisher(for: \.runningApplications)
            .map { applications in
                Set(applications.filter { NSApplication.isFloatingApp($0.bundleIdentifier) })
            }
            .removeDuplicates()
        let changes = ApplicationObservation.floatingWindowChanges(
            applications: panels.handleEvents(receiveOutput: { [weak self] in
                self?.panelExit.keepRunning($0)
            }).map(Array.init).eraseToAnyPublisher(),
            bundleIdentifier: { $0.bundleIdentifier },
            repairs: repairs.eraseToAnyPublisher(),
            settled: { [weak self] app, notification in
                guard let self else { return true }
                return self.confirmedPanel == app ||
                    (notification == .uiElementDestroyed && self.session.owner != app)
            },
            resized: { [weak self] app in self?.panelExit.resized(app) },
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

    private func systemFocus(checkingPanel: Bool, reuseDeparture: Bool = true)
        -> (decision: FocusResolver.Decision<NSRunningApplication>, window: UIElement?, emptyExit: Bool) {
        let owner = session.owner
        let witness = reuseDeparture ? departure.witness(for: owner) : nil
        var empty = false
        let (raw, window) = FocusResolver.system(checkingPanel: checkingPanel, previous: witness ?? owner,
                                                 onEmptyExit: { empty = true })
        return (departure.validate(raw, for: owner, witness: witness, emptyExit: empty), window, empty)
    }

    private func resolve(_ config: Configuration, event: Trigger?) -> Target? {
        confirmedPanel = nil
        refreshPage = false
        if event == nil { forcePublication = false }
        guard config.active, suspensions.isEmpty else {
            session = .init()
            panelExit.cancel()
            departure = .init()
            return nil
        }
        let previous = session.owner
        let wasPanel = NSApplication.isFloatingApp(previous?.bundleIdentifier)
        var checkingPanel = wasPanel
        var acceptingExit = false
        if previous?.isTerminated == true { panelExit.cancel() }
        switch event {
        case .panelExit:
            checkingPanel = true
            acceptingExit = true
        case .rules:
            // Always revoke the old revision before publishing its replacement,
            // independent of Combine's subscription order.
            panelExit.invalidate()
            invalidation.send(())
            forcePublication = true
            refreshPage = true
        case .workspace, nil:
            panelExit.invalidate()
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
        let usesAX = config.usesAX && preferencesVM.permissionsVM.isAccessibilityEnabled
        func ordinaryFrontmost() -> NSRunningApplication? {
            guard let host = NSWorkspace.shared.frontmostApplication,
                  !NSApplication.isSpotlightApp(host.bundleIdentifier), !host.isTerminated else { return nil }
            return host
        }
        if usesAX { panelExit.keepHost(NSWorkspace.shared.frontmostApplication) }
        else { panelExit.cancel() }
        let (raw, window, emptyExit) = usesAX
            ? systemFocus(checkingPanel: checkingPanel, reuseDeparture: panelExit.returningHost != nil)
            : (.confirmed(ordinaryFrontmost()), nil, false)
        var decision = panelExit.resolve(raw, accepting: acceptingExit)
        if case .workspace(let announced?) = event, !announced.isTerminated,
           !wasPanel, !NSApplication.isFloatingApp(announced.bundleIdentifier),
           case .confirmed(let resolved) = decision, resolved == previous,
           FocusResolver.needsActivationCheck(announced: announced, previous: previous,
                                              current: NSWorkspace.shared.frontmostApplication) {
            decision = .pending
        }
        let owner: NSRunningApplication?
        var earlyReturn = false
        switch decision {
        case .permissionLost:
            panelExit.cancel()
            preferencesVM.permissionsVM.refresh()
            departure = .init()
            owner = ordinaryFrontmost()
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
            let refreshing: Bool
            if case .rules = event { refreshing = true } else { refreshing = false }
            let candidate = session.pendingOwner(
                frontmost: ordinaryFrontmost(), checkingPanel: checkingPanel,
                refreshingRules: refreshing, step: step, isPanel: wasPanel,
                exited: previous?.isTerminated == true
            )
            return candidate.map { target($0, usesAX: usesAX) }
        case .confirmed(let resolved):
            recheck = nil
            owner = resolved
            // Revalidate an empty-panel exit at the write boundary even when
            // macOS has not repopulated its system-wide AX attributes yet.
            // A host with ordinary windows can itself support floating panels.
            if case let .confirmed(observed) = raw, observed != owner {
                earlyReturn = true
                if acceptingExit { InputSourceDiagnostics.record("focus.exit verifiedFade") }
            }
            departure.confirmed(from: previous, to: owner, wasPanel: usesAX && wasPanel,
                                usingExitEvidence: earlyReturn || emptyExit)
            if case .independent = event,
               let panel = health.independent(previous: previous, current: owner,
                                              isPanel: { NSApplication.isFloatingApp($0.bundleIdentifier) }),
               !panel.isTerminated {
                InputSourceDiagnostics.record("focus.repair pid=\(panel.processIdentifier)")
                repairs.send(panel)
            }
        }
        if session.accept(owner, window: earlyReturn ? nil : window) {
            confirmedPanel = wasPanel ? previous : owner
            if previous == owner { forcePublication = true }
            if !earlyReturn {
                panelExit.cancel()
                // A frontmost Bob or Eudic window is an ordinary app. Only
                // a panel over the actual preceding host can use this path.
                if usesAX, let owner, let previous, previous != owner,
                   NSApplication.isFloatingApp(owner.bundleIdentifier), previous == ordinaryFrontmost() {
                    panelExit.enter(owner, over: previous)
                }
            }
        }
        guard let owner, !owner.isTerminated else { return nil }
        return target(owner, usesAX: usesAX)
    }

    /// Validate both immediate and delayed writes against the latest observation.
    func selectionFocus(_ context: AppKind) -> SelectionAuthorization {
        let app = context.getApp()
        guard suspensions.isEmpty, !app.isTerminated,
              context.authorizesSelection(in: appKind, hasAddressDefault:
                InputSource.resolvePersistedIdentifier(preferencesVM.preferences.browserAddressDefaultKeyboardId) != nil
              ) else { return .revoked }
        guard preferencesVM.permissionsVM.isAccessibilityEnabled else {
            return FocusResolver.withoutAX(bundleIdentifier: app.bundleIdentifier,
                                           isWebsite: context.getBrowserInfo() != nil,
                                           isFrontmost: app == NSWorkspace.shared.frontmostApplication)
        }
        if context.getBrowserInfo() != nil && waitingForBrowserSelection { return .pendingFocus }
        return ownerAuthorization(app, selecting: true)
    }

    private func ownerAuthorization(_ app: NSRunningApplication, selecting: Bool = false) -> SelectionAuthorization {
        guard suspensions.isEmpty, session.owner == app, !app.isTerminated else { return .revoked }
        if panelExit.returningHost == app && NSWorkspace.shared.frontmostApplication != app { return .revoked }
        let (raw, window, _) = systemFocus(checkingPanel: true)
        if case .permissionLost = raw { preferencesVM.permissionsVM.refresh() }
        let decision = panelExit.resolve(raw, authorizing: selecting)
        return session.authorization(for: app, decision: decision,
                                     window: panelExit.returningHost == app ? nil : window)
    }

    private func target(_ app: NSRunningApplication, usesAX: Bool) -> Target {
        let browser = PreferencesVM.observedBrowser(
            for: app.bundleIdentifier, trusted: usesAX && preferencesVM.permissionsVM.isAccessibilityEnabled,
            preferences: preferencesVM.preferences
        )
        return Target(app: app, browser: browser)
    }
}
