import AppKit
import Carbon
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class SourceReconciliationTests: XCTestCase {
    func testRevisitingAnAppAlwaysResolvesItsConfiguredDefault() {
        let h = AutomaticHarness(rules: ["A": "ZH", "B": "EN"])
        h.submit("A")
        XCTAssertEqual(h.actual, "ZH")
        h.actual = "EN"
        h.observeNotification()
        h.clock.advance(by: 1.5)
        XCTAssertEqual(h.actual, "EN", "A fixed rule does not fight manual changes on the same visit")
        h.submit("B")
        h.submit("A")
        XCTAssertEqual(h.selected, ["ZH", "ZH"])
        XCTAssertEqual(h.actual, "ZH")
    }

    func testManualSelectionCannotCreateADefaultForAnUnconfiguredApp() {
        let h = AutomaticHarness(rules: ["B": "EN"])
        h.actual = "Pinyin"
        h.observeNotification()
        h.submit("B")
        h.clock.advance(by: 2)
        h.submit("A")
        XCTAssertEqual(h.selected, ["EN"])
        XCTAssertEqual(h.actual, "EN")
        XCTAssertFalse(h.gate.hasPendingContext)
    }

    func testIncomingNativeChoiceCannotBeReplayedForAnotherApp() {
        let h = AutomaticHarness(rules: [:])
        h.foreground = "B"
        h.actual = "Pinyin"
        h.observeNotification()
        XCTAssertNil(h.lastExternalOwner)
        h.submit("B")
        h.actual = "Italian"
        h.observeNotification()
        XCTAssertEqual(h.lastExternalOwner, "B")
        h.foreground = "A"
        h.submit("A")
        h.clock.advance(by: 3)
        XCTAssertEqual(h.actual, "Italian")
        XCTAssertTrue(h.selected.isEmpty)
    }

    func testAcceptedUnchangedDefaultDoesNotStartASecondSelection() {
        let h = AutomaticHarness(rules: ["A": "ZH"])
        h.selectionTakesEffect = false
        h.submit("A")
        for _ in 0..<4 {
            h.clock.advance(by: 0.4)
            h.observeNotification()
        }
        XCTAssertEqual(h.selected, ["ZH"])
        XCTAssertEqual(h.actual, "EN")
        XCTAssertFalse(h.gate.hasPendingContext)
        h.submit("B")
        h.selectionTakesEffect = true
        h.submit("A")
        XCTAssertEqual(h.selected, ["ZH", "ZH"])
    }

    func testUnresolvedBrowserAndMissingListsNeverCarryAnEarlierManualKeyboard() {
        let h = AutomaticHarness(rules: ["A": "EN", "site": "Pinyin"])
        for cycle in 0..<2_000 {
            h.sourcesReady = false
            h.actual = "Italian"
            if cycle.isMultiple(of: 2) { h.observeNotification() }
            h.gate.submit(.contextObserved("browser"))
            h.gate.submit(.appChanged("site", protectHandoff: true))
            XCTAssertTrue(h.gate.hasPendingContext)
            h.sourcesReady = true
            h.clock.advance(by: 1.1)
            XCTAssertEqual(h.actual, "Pinyin")
            h.submit("A")
            XCTAssertEqual(h.actual, "EN")
            XCTAssertFalse(h.gate.hasPendingContext)
            h.clock.advance(by: 0.2)
        }
        XCTAssertEqual(h.selected.count, 4_000)
    }

    func testSourceOutageAndSessionLossCancelThePreviousRule() {
        let h = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        for _ in 0..<100 {
            h.alwaysMissing = true
            h.submit("A")
            XCTAssertTrue(h.gate.hasPendingContext)
            h.gate.invalidate()
            h.actions.send(.contextObserved(nil))
            h.alwaysMissing = false
            h.actual = "IT"
            h.observeNotification()
            h.clock.advance(by: 2)
            XCTAssertFalse(h.gate.hasPendingContext)
            XCTAssertNil(h.state.appKind)
            XCTAssertEqual(h.actual, "IT")
        }
        XCTAssertTrue(h.selected.isEmpty)
        h.submit("B")
        XCTAssertEqual(h.selected, ["DE"])
    }

    func testCompletionOnEdgeDoesNotSelectForAnAppWithNoRule() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.actual = "FR"
        harness.submit("B")
        XCTAssertTrue(harness.state.pendingSelections.isEmpty)
        XCTAssertEqual(harness.state.appKind, "B")
        XCTAssertEqual(harness.actual, "FR")
    }

    func testLossOfFocusRetainsOnlyProvenanceAcrossContextGap() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "EN"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.actions.send(.contextObserved(nil))
        harness.submit("B")
        harness.actual = "FR"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "FR")
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertTrue(harness.correctionRequests.isEmpty)
    }

    func testPendingPageVerificationHoldsOnlyTheLatestSelectionUntilReadCompletes() {
        for manual in [false, true] {
            let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
            harness.submit("A")
            harness.submit("B")
            harness.awaitingPage = true
            harness.clock.advance(by: 0.2)
            XCTAssertEqual(harness.selected, ["FR"])
            XCTAssertTrue(harness.gate.hasPendingContext)
            if manual { harness.actual = "ZH" }
            harness.awaitingPage = false
            harness.gate.pageVerified()
            harness.gate.pageVerified()
            XCTAssertEqual(harness.selected, manual ? ["FR"] : ["FR", "DE"])
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testPanelSwitchRecoversAfterOneMissingFocusReadWithoutAnotherContextPublication() {
        for busy in [false, true] {
            for failureAt in [1, 2] {
                let harness = AutomaticHarness(rules: ["host": "Pinyin", "panel": "US"])
                harness.actual = "EN"
                let changes = PassthroughSubject<Void, Never>()
                var session = FocusSession<String, Int>()
                var owner = "host"
                var reachable = true
                var checks = 0
                var checkingDelayedWork = false
                func decision() -> FocusResolver.Decision<String> {
                    FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
                        readApplication: { reachable ? .focused(owner) : .unreachable },
                        readElement: { reachable ? .focused(owner) : .unreachable },
                        isPanel: { $0 == "panel" }, checkingPanel: true)
                }
                harness.focus = {
                    // Immediate writes now validate their owner too. Inject
                    // the intended fault only when the delayed work fires.
                    guard checkingDelayedWork else {
                        return session.authorization(for: owner, decision: decision(), window: owner == "host" ? nil : 1)
                    }
                    checks += 1
                    reachable = checks != failureAt
                    defer { reachable = true }
                    return session.authorization(for: "panel", decision: decision(), window: 1)
                }
                var contexts: [String] = []
                let updates = ApplicationObservation.updates(
                    configurations: Just(true).eraseToAnyPublisher(),
                    events: { _ in changes.eraseToAnyPublisher() },
                    currentApplication: { _, _ -> String? in
                        guard case .confirmed(let app) = decision() else { return session.owner }
                        _ = session.accept(app, window: app == "panel" ? 1 : nil)
                        return app
                    },
                    refreshExisting: { _ in },
                    observe: { app, _ in Just(app).eraseToAnyPublisher() }
                )
                let token = ApplicationObservation.contexts(
                    observations: updates, forcedRefreshes: Empty<String?, Never>().eraseToAnyPublisher(),
                    sameContext: ==
                ).sink { app in
                    guard let app else { return }
                    contexts.append(app)
                    harness.submit(app)
                }
                defer { token.cancel() }
                harness.clock.advance(by: busy ? 0.2 : 0.05)
                harness.selectionAccepted = !busy
                harness.rejectionStatus = Int32(kEBUSYErr)
                owner = "panel"
                changes.send(())
                checkingDelayedWork = true
                harness.selectionAccepted = true
                harness.clock.advance(by: busy ? 0.19 : 0.071)
                XCTAssertTrue(harness.gate.hasPendingContext)
                XCTAssertEqual(harness.actual, "Pinyin")
                for _ in 0..<10 {
                    changes.send(())
                    harness.observeNotification()
                    harness.clock.advance(by: 1)
                }
                XCTAssertEqual(contexts, ["host", "panel"])
                XCTAssertEqual(harness.actual, "US")
                XCTAssertEqual(harness.selected, busy ? ["Pinyin", "US", "US"] : ["Pinyin", "US"])
                XCTAssertEqual(harness.clock.maximumScheduledCount, 1)
                XCTAssertFalse(harness.gate.hasPendingContext)
                for pair in zip(harness.attemptTimes, harness.attemptTimes.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(pair.1 - pair.0, 0.12 - 0.000_001)
                }
            }
        }
    }

    func testMissingFocusPreservesCorrectionIdentityAndOriginalDeadline() {
        for failureAt in [1, 2] {
            let harness = pendingNoOpHarness()
            harness.clock.advance(by: 0.25)
            var checks = 0
            harness.focus = { checks += 1; return checks == failureAt ? .pendingFocus : .allowed }
            harness.actual = "ZH"
            harness.observeNotification()
            let request = harness.correctionRequests[0]
            for _ in 0..<20 {
                harness.actions.send(.resume(request))
                harness.observeNotification()
            }
            XCTAssertEqual(harness.selected, ["ZH"])
            harness.clock.advance(by: 0.09)
            XCTAssertEqual(harness.selected, ["ZH", "EN"])
            XCTAssertEqual(harness.state.pendingSelections.last?.expiresAt, 1)
            XCTAssertEqual(harness.state.pendingSelections.last?.allowsLateCorrection, false)
            harness.actions.send(.resume(request))
            harness.clock.advance(by: 2)
            XCTAssertEqual(harness.selected, ["ZH", "EN"])
        }
    }

    func testFocusRecheckCannotRestartTheBusyBudgetOrExtendItsDeadline() {
        let harness = AutomaticHarness(rules: ["panel": "US"])
        harness.rejectionStatus = Int32(kEAGAINErr)
        harness.selectionAccepted = false
        var checks = 0
        harness.submit("panel")
        harness.focus = { checks += 1; return checks <= 2 ? .pendingFocus : .allowed }
        harness.clock.advance(by: 10)
        XCTAssertEqual(harness.selected, ["US", "US"])
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.clock.maximumScheduledCount, 1)

        let expired = pendingNoOpHarness()
        expired.clock.advance(by: 0.94)
        expired.focus = { .pendingFocus }
        expired.actual = "ZH"
        expired.observeNotification()
        XCTAssertFalse(expired.gate.hasPendingContext, "No useful recheck would fit inside this ticket")
        expired.clock.advance(by: 0.5)
        XCTAssertEqual(expired.selected, ["ZH"])
    }

    func testRepeatedIndeterminateFocusHasBoundedCostAndNoBlindWrite() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        var checks = 0
        harness.submit("A")
        harness.focus = { checks += 1; return .pendingFocus }
        harness.submit("B")
        harness.clock.advance(by: 10)
        XCTAssertEqual(checks, 5)
        XCTAssertEqual(harness.clock.maximumScheduledCount, 1)
        XCTAssertEqual(harness.clock.scheduledCount, 0)
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.state.appKind, "B")
    }

    func testFocusRecoveryHonorsManualChoiceReplacementRevisionAndConfirmedExit() {
        for event in ["manual", "silent manual", "edit", "owner", "window", "trust", "replacement"] {
            let harness = AutomaticHarness(rules: ["A": "FR", "panel": "US", "C": "IT"])
            var session = FocusSession<String, Int>()
            _ = session.accept("panel", window: 1)
            var decision: FocusResolver.Decision<String> = .pending
            var window = 1
            harness.submit("A")
            harness.focus = { session.authorization(for: "panel", decision: decision, window: window) }
            harness.submit("panel")
            harness.clock.advance(by: 0.13)
            let staleTimer = harness.clock.lastCallback
            decision = .confirmed("panel")
            switch event {
            case "manual": harness.actual = "ZH"; harness.observeNotification()
            case "silent manual": harness.actual = "ZH"
            case "edit": harness.gate.invalidate()
            case "owner": decision = .confirmed("A")
            case "window": window = 2
            case "trust": decision = .permissionLost
            case "replacement":
                harness.focus = { .allowed }
                harness.submit("C")
            default: XCTFail()
            }
            harness.clock.advance(by: 1.5)
            staleTimer?()
            XCTAssertEqual(harness.selected, event == "replacement" ? ["FR", "IT"] : ["FR"], event)
            XCTAssertFalse(harness.gate.hasPendingContext, event)
            if event.contains("manual") { XCTAssertEqual(harness.state.actualSource, "ZH") }
        }
    }

    func testNativeResolutionCannotReviveAnInvalidatedOrExpiredFocusRequest() {
        for event in ["revision", "manual", "deadline", "focus"] {
            let harness = AutomaticHarness(rules: ["A": "FR", "B": "US"])
            harness.submit("A")
            harness.submit("B")
            harness.duringResolution = { [weak harness] in
                switch event {
                case "revision": harness?.gate.invalidate()
                case "manual": harness?.actual = "ZH"
                case "deadline": harness?.clock.now = 1
                case "focus": harness?.focus = { .revoked }
                default: XCTFail()
                }
            }
            harness.clock.advance(by: 2)
            XCTAssertEqual(harness.selected, ["FR"], event)
            XCTAssertFalse(harness.gate.hasPendingContext)
            if event == "manual" { XCTAssertEqual(harness.state.actualSource, "ZH") }
        }
    }

    func testPageHeldWhileRecheckingFocusCannotExtendASelection() {
        for hold in [0.1, 2] {
            let harness = AutomaticHarness(rules: ["A": "FR", "B": "US"])
            harness.submit("A")
            harness.focus = { .pendingFocus }
            harness.submit("B")
            harness.clock.advance(by: 0.13)
            harness.awaitingPage = true
            harness.clock.advance(by: hold)
            harness.focus = { .allowed }
            harness.awaitingPage = false
            harness.gate.pageVerified()
            harness.gate.pageVerified()
            XCTAssertEqual(harness.selected, hold < 1 ? ["FR", "US"] : ["FR"])
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testTimeoutDuringRuleLookupStillObservesManualChangesInTheNewApp() {
        let harness = AutomaticHarness(rules: ["B": "FR"])
        harness.beforeRuleLookup = { [weak harness] name in
            if name == "B" { harness?.clock.now += 1 }
        }
        harness.submit("B")
        XCTAssertTrue(harness.selected.isEmpty)
        XCTAssertEqual(harness.state.appKind, "B")
        harness.actual = "IT"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "IT")
    }

    func testLateCompletionFoundJustBeforePageVerificationDoesNotSpendFocusDelay() {
        let harness = pendingNoOpHarness()
        harness.clock.advance(by: 0.94)
        harness.awaitingPage = true
        harness.focus = { .pendingFocus }
        harness.selectionTakesEffect = true
        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.clock.scheduledCount, 0)
        harness.focus = { .allowed }
        harness.awaitingPage = false
        harness.gate.pageVerified()
        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.actual, "EN")
    }

    func testWorkspaceOnlyFocusAllowsOrdinaryWindowsOfPanelCapableApps() {
        for bundle in ["com.hezongyidev.Bob", "com.eusoft.eudic", "com.example.editor"] {
            XCTAssertEqual(FocusResolver.withoutAX(bundleIdentifier: bundle, isWebsite: false, isFrontmost: true), .allowed)
            XCTAssertEqual(FocusResolver.withoutAX(bundleIdentifier: bundle, isWebsite: false, isFrontmost: false), .revoked)
            XCTAssertEqual(FocusResolver.withoutAX(bundleIdentifier: bundle, isWebsite: true, isFrontmost: true), .revoked)
        }
        for bundle in NSApplication.spotlightBundleIdentifiers {
            XCTAssertEqual(FocusResolver.withoutAX(bundleIdentifier: bundle, isWebsite: false, isFrontmost: true), .revoked)
        }
    }

    func testPageVerificationHonorsManualChangesAndRuleRefresh() {
        let clock = GateClock()
        var actual = "US"
        var reading = false
        var focusRevision: UInt = 0
        let actions = SourceReconciliationCore.SerializedActionRelay<Action>(onFault: { XCTFail("\($0)") })
        let gate = SourceReconciliationCore.AutomaticContextGate<Action>(
            now: { clock.now }, schedule: clock.schedule, awaitingPage: { reading },
            apply: { actions.send($0) }
        )
        let contexts = ContextSelection(gate: gate, actions: actions)
        let app = NSRunningApplication.current
        let page = browserContext(path: "page")
        let address = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
            url: page.getBrowserInfo()?.url, rule: nil, isFocusedOnAddressBar: true))
        let unknown = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
            url: nil, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false))
        var pageDefault = "DE"
        var attempts: [String] = []
        let token = SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: Snapshot(appKind: nil, inputSource: actual, inputSourceChangeReason: .system),
            dependencies: {
                .init(
                    readActual: { actual },
                    rule: { context in
                        guard !context.isUnresolvedWebsite else { return nil }
                        let target = context.getBrowserInfo()?.isFocusedOnAddressBar == true ? "US" : pageDefault
                        return (target, Reason.specified)
                    },
                    select: { target, _, _, authorize in
                        InputSourceSwitcher.selectResolvedInputSource(
                            resolve: { target }, authorizeSelection: authorize,
                            onSelectionAttempt: gate.recordSelectionAttempt,
                            select: { source in attempts.append(source); actual = source; return .accepted }
                        )
                    },
                    noChanges: .noChanges, system: .system, gate: gate,
                    didObserveExternalChange: { _, owner in
                        contexts.externalChange(in: owner, reading: reading, focusRevision: focusRevision)
                    },
                    now: { clock.now }, enqueueLateCorrection: { actions.send(.resume($0)) },
                    selectionFocus: { _ in reading ? .pendingFocus : .allowed }
                )
            },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { _ in }
        defer { token.cancel(); gate.cancel() }

        // The outgoing app's unreported manual change predates browser activation.
        actual = "IT"
        contexts.receive(unknown, focusRevision: focusRevision)
        contexts.receive(address, focusRevision: focusRevision)
        contexts.pageVerified()
        XCTAssertEqual(actual, "US")
        reading = true
        actual = "Pinyin"
        actions.send(.inputSourceChanged(actual))
        focusRevision += 1
        reading = false
        contexts.receive(page, focusRevision: focusRevision)
        contexts.pageVerified()
        XCTAssertTrue(gate.hasPendingContext)
        reading = true
        clock.advance(by: 0.2)
        actions.send(.inputSourceChanged(actual))
        reading = false
        contexts.pageVerified()
        XCTAssertEqual(actual, "DE")

        // A same-page interruption retains a deliberate choice exactly once.
        reading = true
        actual = "FR"
        actions.send(.inputSourceChanged(actual))
        reading = false
        contexts.pageVerified()
        XCTAssertEqual(actual, "FR")
        contexts.pageVerified()

        // A real edit survives an intermediate unreadable page and re-applies.
        contexts.invalidate()
        contexts.receive(unknown, focusRevision: focusRevision)
        contexts.pageVerified()
        pageDefault = "US"
        clock.advance(by: 0.2)
        contexts.receive(page, focusRevision: focusRevision)
        contexts.pageVerified()
        XCTAssertEqual(attempts, ["US", "DE", "US"])
        XCTAssertEqual(actual, "US")
    }

    func testSustainedFocusFaultsAndRecoveriesKeepOneTimerAndRespectUserInput() {
        let harness = AutomaticHarness(rules: ["A": "Pinyin", "B": "US"])
        for cycle in 0..<1_000 {
            harness.focus = { .allowed }
            harness.submit("A")
            harness.submit("B")
            harness.focus = { .pendingFocus }
            harness.clock.advance(by: 0.15)
            if cycle.isMultiple(of: 3) {
                harness.actual = "FR"
                harness.observeNotification()
            }
            harness.focus = { .allowed }
            harness.clock.advance(by: 1.2)
            XCTAssertEqual(harness.actual, cycle.isMultiple(of: 3) ? "FR" : "US")
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
        XCTAssertEqual(harness.clock.maximumScheduledCount, 1)
        XCTAssertEqual(harness.clock.scheduledCount, 0)
        for pair in zip(harness.attemptTimes, harness.attemptTimes.dropFirst()) {
            XCTAssertGreaterThanOrEqual(pair.1 - pair.0, 0.12 - 0.000_001)
        }
    }

    func testImmediateAndQueuedSelectionRecheckOwnerAfterTargetResolution() {
        for delayed in [false, true] {
            let harness = AutomaticHarness(rules: ["A": "Pinyin", "B": "US"])
            harness.submit("A")
            harness.clock.advance(by: delayed ? 0.03 : 0.3)
            var owner = "B"
            var checks = 0
            harness.focus = { checks += 1; return owner == "B" ? .allowed : .revoked }
            harness.duringResolution = { owner = "A" }
            harness.submit("B")
            harness.clock.advance(by: 0.6)
            XCTAssertEqual(checks, delayed ? 2 : 1)
            XCTAssertEqual(harness.selected, ["Pinyin"])
            XCTAssertEqual(harness.actual, "Pinyin")
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testRevokedOwnerCannotSwitchDuringResolution() {
        for delayed in [false, true] {
            let harness = AutomaticHarness(rules: ["A": "Pinyin", "B": "US"])
            harness.submit("A")
            harness.clock.advance(by: delayed ? 0.03 : 0.3)
            harness.duringResolution = { [weak harness] in
                harness?.actual = "Italian"
                harness?.focus = { .revoked }
            }
            harness.submit("B")
            harness.clock.advance(by: 1.2)
            XCTAssertEqual(harness.selected, ["Pinyin"])
            XCTAssertEqual(harness.state.actualSource, "Italian")
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testInconclusiveFirstWriteHoldsNewContextUntilVerifiedOrSuperseded() {
        for event in ["confirmed", "manual", "replaced", "expired"] {
            let harness = AutomaticHarness(rules: ["panel": "US", "C": "IT"])
            harness.focus = { .pendingFocus }
            harness.submit("panel")
            XCTAssertEqual(harness.state.appKind, "panel")
            XCTAssertTrue(harness.gate.hasPendingContext)
            XCTAssertTrue(harness.selected.isEmpty)
            harness.focus = { .allowed }
            switch event {
            case "manual": harness.actual = "FR"
            case "replaced": harness.submit("C")
            case "expired": harness.resolutionDuration = 1.2
            default: break
            }
            harness.clock.advance(by: 2)
            XCTAssertEqual(harness.selected, event == "confirmed" ? ["US"] : event == "replaced" ? ["IT"] : [], event)
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testUnavailableSourceListWaitsWithinTheSameDefaultDeadline() {
        for outcome in ["recovered", "manual", "missing"] {
            let harness = AutomaticHarness(rules: ["B": "Pinyin"])
            harness.sourcesReady = false
            harness.submit("B")
            XCTAssertTrue(harness.selected.isEmpty)
            XCTAssertTrue(harness.gate.hasPendingContext)
            if outcome == "manual" {
                harness.actual = "Italian"
                harness.observeNotification()
            }
            harness.sourcesReady = outcome != "missing"
            harness.clock.advance(by: 1.5)
            XCTAssertEqual(harness.selected, outcome == "recovered" ? ["Pinyin"] : [])
            XCTAssertFalse(harness.gate.hasPendingContext)
        }
    }

    func testUnidentifiedReadDoesNotBecomeTheNewBaseline() {
        for missing in [1, 2, 3] {
            let harness = AutomaticHarness(rules: ["B": "Pinyin"])
            harness.missingRead = missing
            harness.submit("B")
            if missing <= 2 {
                XCTAssertTrue(harness.selected.isEmpty)
                XCTAssertTrue(harness.gate.hasPendingContext)
                XCTAssertEqual(harness.state.actualSource, "EN")
            } else {
                XCTAssertEqual(harness.state.pendingSelections.last?.requestedSource, "Pinyin")
            }
            harness.observeNotification()
            harness.clock.advance(by: 1.2)
            XCTAssertEqual(harness.selected, ["Pinyin"])
            XCTAssertEqual(harness.actual, "Pinyin")
        }
    }

    func testUnidentifiedReadbackPreservesAnOlderIntentWithoutInventingAUserChoice() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.2)
        harness.missingRead = harness.directReads + 3
        harness.submit("B")
        XCTAssertEqual(harness.state.pendingSelections.map(\.requestedSource), ["FR", "DE"])
        harness.actual = "FR"
        harness.observeNotification()
        harness.actual = "DE"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "DE")
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testIndefiniteMissingSourceIsBoundedAndRevocationProtectsManualChoice() {
        for manual in [true, false] {
            let harness = AutomaticHarness(rules: ["B": "US"])
            harness.alwaysMissing = true
            harness.submit("B")
            if manual {
                harness.actual = "Pinyin"
                harness.alwaysMissing = false
                harness.observeNotification()
            }
            harness.clock.advance(by: 3)
            XCTAssertTrue(harness.selected.isEmpty)
            XCTAssertFalse(harness.gate.hasPendingContext)
            XCTAssertLessThanOrEqual(harness.directReads, 5)
            if manual { XCTAssertEqual(harness.actual, "Pinyin") }
        }
    }

    func testUnidentifiedNotificationsAreNotDeliveredAsSourceChanges() {
        let triggers = PassthroughSubject<Void, Never>()
        var source: String? = nil
        var values: [String] = []
        let token = SourceReconciliationCore.observations(tokens: triggers.eraseToAnyPublisher(),
            readActual: { source }, observed: { _ in }).sink { values.append($0) }
        defer { token.cancel() }
        for value: String? in [nil, "US", nil, "US", nil, "Pinyin"] {
            source = value
            triggers.send(())
        }
        XCTAssertEqual(values, ["US", "US", "Pinyin"])
    }

    func testDelayedWritesRequireFreshFocusEvenBeforeAXDelivery() {
        let ordinary = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        ordinary.submit("A")
        ordinary.submit("B")
        ordinary.focus = { .revoked }
        ordinary.clock.advance(by: 1)
        XCTAssertEqual(ordinary.selected, ["FR"])

        let correction = pendingNoOpHarness()
        correction.actual = "ZH"
        correction.observeNotification()
        correction.focus = { .revoked }
        correction.clock.advance(by: 1)
        XCTAssertEqual(correction.selected, ["ZH"])
    }

    func testReversedCompletionCorrectsOnceThenHonorsManualInput() {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.18)
        harness.selectionTakesEffect = true
        harness.submit("B")
        XCTAssertEqual(harness.state.actualSource, "FR")
        harness.clock.advance(by: 0.22)
        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.selected, ["ZH", "FR", "FR"])
        XCTAssertEqual(harness.actual, "FR")
        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "ZH")
    }

    func testNewerOutstandingRequestOutranksOlderCompletion() {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.18)
        harness.submit("B")
        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertEqual(harness.selected, ["ZH", "FR"])
        harness.actual = "FR"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "FR")
        XCTAssertEqual(harness.correctionRequests.count, 0)
    }

    func testNewestTenUnfinishedRequestsHaveBoundedLifetime() {
        let deps = SourceReconciliationCore.Dependencies<String, String, Reason>(
            readActual: { "EN" }, rule: { ($0, .specified) }, select: { _, _, _, _ in .accepted },
            noChanges: .noChanges, system: .system, now: { 0 }
        )
        var state = SourceReconciliationCore.Snapshot(appKind: "A", inputSource: "EN",
                                                       inputSourceChangeReason: Reason.noChanges)
        for index in 0..<100 {
            state = SourceReconciliationCore.reduce(state, .appChanged("source-\(index)"), deps: deps, sameContext: ==)
        }
        XCTAssertEqual(state.pendingSelections.map(\.requestedSource), (90..<100).map { "source-\($0)" })
        XCTAssertTrue(state.pendingSelections.allSatisfy { $0.expiresAt == 1 })
        state = SourceReconciliationCore.reduce(state, .inputSourceChanged("manual"), deps: deps, sameContext: ==)
        XCTAssertTrue(state.pendingSelections.isEmpty)
    }

    func testResolutionLatencyDoesNotConsumeTheMinimumSelectionInterval() {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "FR"])
        harness.resolutionDuration = 0.09
        harness.submit("A")
        harness.resolutionDuration = 0
        harness.clock.advance(by: 0.03)
        harness.submit("B")
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.10)
        XCTAssertEqual(harness.attemptTimes.count, 2)
        XCTAssertEqual(harness.attemptTimes[1] - harness.attemptTimes[0], 0.12, accuracy: 0.000001)
    }

    func testTemporaryRejectionRetriesAtMostOnceAndRechecksAuthority() {
        for reason in ["busy", "success", "manual", "focus", "rule", "context", "expired", "permanent"] {
            let harness = AutomaticHarness(rules: ["A": "ZH"])
            harness.selectionAccepted = false
            harness.rejectionStatus = reason == "permanent" ? -50 : Int32(kEBUSYErr)
            harness.submit("A")
            switch reason {
            case "manual": harness.actual = "IT"
            case "success": harness.selectionAccepted = true
            case "focus": harness.focus = { .revoked }
            case "rule": harness.rules["A"] = "DE"
            case "context": harness.submit("other")
            case "expired": harness.resolutionDuration = 2
            default: break
            }
            harness.clock.advance(by: 3)
            harness.observeNotification()
            XCTAssertEqual(harness.selected.count, ["busy", "success"].contains(reason) ? 2 : 1, reason)
            XCTAssertFalse(harness.gate.hasPendingContext, reason)
            if reason == "manual" { XCTAssertEqual(harness.state.actualSource, "IT") }
            if reason == "success" { XCTAssertEqual(harness.actual, "ZH") }
        }
    }

    private enum Reason: Equatable {
        case noChanges, system, specified
    }

    private typealias Action = SourceReconciliationCore.Action<AppKind, String>
    private typealias Snapshot = SourceReconciliationCore.Snapshot<AppKind, String, Reason>

    func testAutomaticGateRetainsOnlyLatestPendingContextAndReleasesItOnCancellation() {
        let clock = GateClock()
        var probes: [WeakLifetimeProbe] = []
        let gate = selectionGate(for: LifetimeProbe.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { _ in }
        )
        func submit(_ id: Int) {
            let context = LifetimeProbe(id: id)
            probes.append(WeakLifetimeProbe(context))
            gate.submit(context)
        }

        for id in 0...1_000 { submit(id) }
        XCTAssertTrue(probes.dropLast().allSatisfy { $0.value == nil })
        XCTAssertNotNil(probes.last?.value)
        XCTAssertEqual(clock.scheduledCount, 1)
        gate.cancelPending()
        XCTAssertEqual(clock.scheduledCount, 0)
        XCTAssertTrue(probes.allSatisfy { $0.value == nil })
    }

    func testRelayQueueAndDeliveryFaultsReleaseQueuedPayloads() {
        typealias Relay = SourceReconciliationCore.SerializedActionRelay<LifetimeProbe>
        let cases: [(Relay.Limits, Bool, Relay.Fault)] = [
            (.init(maxQueued: 4, maxDeliveriesPerDrain: 10), true, .queuedLimit(4)),
            (.init(maxQueued: 4, maxDeliveriesPerDrain: 3), false, .deliveryLimit(3)),
        ]
        for (limits, floodsQueue, expectedFault) in cases {
            var faults: [Relay.Fault] = []
            var probes: [WeakLifetimeProbe] = []
            let relay = Relay(limits: limits, onFault: { faults.append($0) })
            func send(_ id: Int) {
                let payload = LifetimeProbe(id: id)
                probes.append(WeakLifetimeProbe(payload))
                relay.send(payload)
            }
            let token = relay.publisher.sink { payload in
                if floodsQueue {
                    if payload.id == 0 { for id in 1...20 { send(id) } }
                } else if payload.id < 20 {
                    send(payload.id + 1)
                }
            }
            send(0)
            XCTAssertEqual(faults, [expectedFault])
            XCTAssertTrue(probes.allSatisfy { $0.value == nil })
            send(100)
            XCTAssertEqual(faults, [expectedFault], "A terminal relay must not enqueue or report the fault repeatedly")
            XCTAssertTrue(probes.allSatisfy { $0.value == nil })
            token.cancel()
        }
    }

    func testLostContextTracksTheActualKeyboardWithoutSelecting() {
        let harness = AutomaticHarness(rules: [:])
        harness.submit("A")

        harness.actions.send(.contextObserved(nil))
        harness.actual = "ZH"
        harness.observeNotification()

        XCTAssertNil(harness.state.appKind)
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.actualSource, "ZH")
    }

    func testAutomaticBurstAppliesFirstAndLatestWithOnePendingTimer() {
        let clock = GateClock()
        var applied: [Int] = []
        var observed: [Int] = []
        let gate = selectionGate(for: Int.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { observed.append($0) }, apply: { applied.append($0) }
        )

        for context in 0..<100 { gate.submit(context) }
        XCTAssertEqual(applied, [0])
        XCTAssertEqual(observed.last, 99)
        XCTAssertEqual(clock.maximumScheduledCount, 1)
        XCTAssertTrue(gate.hasPendingContext)

        clock.advance(by: 0.12)
        XCTAssertEqual(applied, [0, 99])
        XCTAssertFalse(gate.hasPendingContext)
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testSustainedAutomaticBurstHasBoundedRateAndKeepsLatestContext() {
        let clock = GateClock()
        var applied: [(Int, TimeInterval)] = []
        let gate = selectionGate(for: Int.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append(($0, clock.now)) }
        )

        for context in 0..<100 {
            gate.submit(context)
            clock.advance(by: 0.01)
        }
        clock.advance(by: 0.12)

        XCTAssertEqual(applied.first?.0, 0)
        XCTAssertEqual(applied.last?.0, 99)
        XCTAssertLessThanOrEqual(applied.count, 10)
        for (before, after) in zip(applied, applied.dropFirst()) {
            XCTAssertGreaterThanOrEqual(after.1 - before.1, 0.12 - 0.000_001)
        }
        XCTAssertEqual(clock.maximumScheduledCount, 1)
    }

    func testAutomaticSelectionAfterIdleRemainsImmediate() {
        let clock = GateClock()
        var applied: [String] = []
        let gate = selectionGate(for: String.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append($0) }
        )

        gate.submit("first")
        clock.advance(by: 1)
        gate.submit("after idle")

        XCTAssertEqual(applied, ["first", "after idle"])
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testReplacingExpiredPendingContextMakesOldCallbackHarmless() {
        let clock = GateClock()
        var applied: [Int] = []
        let gate = selectionGate(for: Int.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append($0) }
        )
        gate.submit(0)
        gate.submit(1)
        let obsoleteCallback = clock.lastCallback

        // Model a main queue that has not yet delivered the old timer.
        clock.now = 0.2
        gate.submit(2)
        obsoleteCallback?()

        XCTAssertEqual(applied, [0, 2])
        XCTAssertFalse(gate.hasPendingContext)
    }

    func testCancellingAutomaticGateDiscardsPendingAndAlreadyQueuedCallbacks() {
        let clock = GateClock()
        var applied: [Int] = []
        let gate = selectionGate(for: Int.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append($0) }
        )
        gate.submit(0)
        gate.submit(1)
        let callback = clock.lastCallback
        gate.cancel()
        callback?()
        clock.advance(by: 1)
        gate.submit(2)

        XCTAssertEqual(applied, [0])
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testDroppingAutomaticGateCancelsItsTimer() {
        let clock = GateClock()
        var applied: [Int] = []
        var gate: SourceReconciliationCore.AutomaticContextGate<Int>? = selectionGate(for: Int.self,
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append($0) }
        )
        gate?.submit(0)
        gate?.submit(1)
        let callback = clock.lastCallback
        gate = nil
        callback?()
        clock.advance(by: 1)

        XCTAssertEqual(applied, [0])
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testRepeatedSourceObservationKeepsPendingButExternalChangeCancelsIt() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.submit("A")
        harness.submit("B")
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.actual = "ZH"
        harness.observeNotification()
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.state.actualSource, "ZH")
    }

    func testDeferredContextRespondsToManualChanges() {
        let harness = AutomaticHarness(rules: ["A": "DE", "B": "FR", "C": "FR"])
        harness.submit("A")
        harness.submit("B")
        harness.submit("C")
        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.selected, ["DE"])

        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.lastExternalOwner, "C")
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["DE"], "Pending automatic defaults must not undo a source change")
    }

    func testContextReadDetectsSourceChangeBeforeItsNotification() {
        let harness = AutomaticHarness(rules: ["A": "DE", "B": "FR", "C": "FR"])
        harness.submit("A")
        harness.submit("B")
        harness.actual = "ZH"
        harness.submit("C")
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertFalse(harness.gate.hasPendingContext)

        harness.observeNotification()
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["DE"])
        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.lastExternalOwner, "B")
    }

    func testSynchronousSelectionUpdatesActualBaselineBeforeNextPendingContext() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.submit("A")
        XCTAssertEqual(harness.actual, "FR")
        harness.submit("B")
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
        XCTAssertEqual(harness.actual, "DE")
    }

    func testOptimisticSelectionDoesNotMakeUnchangedActualSampleCancelPending() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.actual, "EN")
        harness.submit("B")
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testOldAsynchronousSelectionCompletingKeepsNewPendingRequest() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.submit("B")

        // A's recent requested source is recognized without writing its
        // automatic completion into a new manual change.
        harness.actual = "FR"
        harness.observeNotification()
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testLateAutomaticCompletionCorrectsAnAlreadySatisfiedNewContext() {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "EN"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.submit("B")
        XCTAssertEqual(harness.actual, "EN")
        XCTAssertFalse(harness.gate.hasPendingContext)

        harness.actual = "ZH"
        harness.selectionTakesEffect = true
        harness.observeNotification()
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.actual, "EN")
        XCTAssertEqual(harness.state.appKind, "B")
        XCTAssertEqual(harness.actual, "EN")
    }

    func testManualChangeDuringCorrectiveRuleLookupPreventsTheSelection() {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "EN"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.submit("B")
        harness.clock.advance(by: 0.2)
        var lookups = 0
        harness.beforeRuleLookup = { [weak harness] context in
            guard context == "B" else { return }
            lookups += 1
            if lookups == 2 { harness?.actual = "DE" }
        }
        harness.actual = "ZH"
        harness.selectionTakesEffect = true
        harness.observeNotification()

        XCTAssertEqual(harness.selected, ["ZH"], "A manual choice during lookup must not be overwritten")
        XCTAssertEqual(harness.actual, "DE")
        XCTAssertEqual(harness.state.actualSource, "DE")
    }

    func testRepeatedSamplesAndDuplicateActionKeepOneDeferredCorrection() {
        let harness = pendingNoOpHarness()
        harness.actual = "ZH"
        harness.selectionTakesEffect = true
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.observeNotification()
        harness.actions.send(.resume(request))
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.12)
        harness.observeNotification()
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.correctionRequests.count, 1)
        XCTAssertEqual(harness.actual, "EN")
    }

    func testSameContextRuleEditIsProtectedFromItsOldCompletion() {
        let harness = AutomaticHarness(rules: ["A": "ZH"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.rules["A"] = "EN"
        harness.submit("A")
        harness.actual = "ZH"
        harness.selectionTakesEffect = true
        harness.observeNotification()
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.actual, "EN")
    }

    func testCompletionAtTheOriginalDeadlineCannotRequestCorrection() {
        let harness = pendingNoOpHarness()
        harness.clock.advance(by: 1)
        harness.actual = "ZH"
        harness.observeNotification()

        XCTAssertTrue(harness.correctionRequests.isEmpty)
        XCTAssertEqual(harness.selected, ["ZH"])
        XCTAssertEqual(harness.state.actualSource, "ZH")
    }

    func testDeferredCorrectionCannotDispatchAtItsOriginalDeadline() {
        let harness = pendingNoOpHarness()
        harness.rules["C"] = "FR"
        harness.clock.advance(by: 0.88)
        harness.selectionAccepted = false
        harness.submit("C")
        harness.submit("B")
        harness.selectionAccepted = true
        harness.selectionTakesEffect = true
        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.clock.now, 1, accuracy: 0.000001)
        XCTAssertEqual(harness.selected, ["ZH", "FR"])
        XCTAssertEqual(harness.actual, "ZH")
        XCTAssertFalse(harness.gate.hasPendingContext)
    }

    func testObservedSourceRoundTripCannotReviveACancelledCorrection() {
        let harness = pendingNoOpHarness()
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.actual = "DE"
        harness.observeNotification()
        harness.actual = "ZH"
        harness.observeNotification()
        harness.actions.send(.resume(request))
        harness.clock.advance(by: 0.2)

        XCTAssertEqual(harness.selected, ["ZH"])
        XCTAssertEqual(harness.state.actualSource, "ZH")
        XCTAssertFalse(harness.gate.hasPendingContext)
    }

    func testDeduplicatedPublishedStateCannotAuthorizeARevokedTicket() {
        let harness = pendingNoOpHarness()
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.selectionAccepted = false
        harness.submit("B")
        harness.clock.advance(by: 0.12)
        // Context/source publication is unchanged. The scan's revoked ticket,
        // not this deliberately stale published metadata, must decide admission.
        XCTAssertTrue(harness.state.pendingCorrection === request)
        harness.selectionAccepted = true
        harness.selectionTakesEffect = true
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.actual, "ZH")
    }

    func testANewerPendingContextOutranksAQueuedCorrection() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.rules["C"] = "FR"
        harness.submit("C")
        harness.actions.send(.resume(request))
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.selectionTakesEffect = true
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["ZH", "FR"])
        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.actual, "FR")
    }

    func testContextLossDiscardsAQueuedCorrection() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.actions.send(.contextObserved(nil))
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH"])
        XCTAssertNil(harness.state.appKind)
    }

    func testMissingOrUnavailableRuleDiscardsCorrection() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        // A deleted rule, unresolved website and unavailable source all resolve
        // to no automatic target at the coordinator's existing rule boundary.
        harness.rules["B"] = nil
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH"])
        XCTAssertFalse(harness.gate.hasPendingContext)
    }

    func testFreshSourceReadRespectsAManualChangeBeforeItsNotification() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.actual = "DE"
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH"])
        XCTAssertEqual(harness.actual, "DE")
        XCTAssertEqual(harness.state.actualSource, "DE")
    }

    func testCorrectiveDispatchUsesTheLatestAvailableRule() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.actual = "ZH"
        harness.observeNotification()
        harness.rules["B"] = "FR"
        harness.selectionTakesEffect = true
        harness.actions.send(.resume(harness.correctionRequests[0]))
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["ZH", "FR"])
        XCTAssertEqual(harness.actual, "FR")
    }

    func testRejectedCorrectionDoesNotRetryOnLaterSamples() {
        let harness = pendingNoOpHarness()
        harness.actual = "ZH"
        harness.selectionAccepted = false
        harness.observeNotification()
        harness.clock.advance(by: 0.12)
        harness.selectionAccepted = true
        harness.selectionTakesEffect = true
        harness.observeNotification()
        harness.clock.advance(by: 2)
        harness.observeNotification()

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.actual, "ZH")
        XCTAssertFalse(harness.gate.hasPendingContext)
    }

    func testCorrectionCannotFundAnotherCorrectionWhenItsOwnCompletionIsLate() {
        let harness = pendingNoOpHarness()
        harness.actual = "ZH"
        harness.observeNotification()
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.state.pendingSelections.last?.expiresAt, 1)
        XCTAssertEqual(harness.state.pendingSelections.last?.allowsLateCorrection, false)
        harness.rules["C"] = "ZH"
        harness.submit("C")
        harness.actual = "EN"
        harness.observeNotification()
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.correctionRequests.count, 1)
    }

    func testCorrectiveIntentExpiresAtTheOriginalRatherThanRenewedDeadline() {
        let harness = pendingNoOpHarness()
        harness.clock.advance(by: 0.8)
        harness.actual = "ZH"
        harness.observeNotification()
        harness.rules["C"] = "ZH"
        harness.submit("C")
        harness.clock.advance(by: 0.2)
        harness.actual = "EN"
        harness.observeNotification()

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.correctionRequests.count, 1)
    }

    func testSynchronousDuplicateCorrectiveCallbacksCannotSpendTicketTwice() {
        let harness = pendingNoOpHarness()
        harness.automaticallyEnqueuesCorrections = false
        harness.clock.advance(by: 0.2)
        harness.actual = "ZH"
        harness.observeNotification()
        let request = harness.correctionRequests[0]
        harness.onSelection = { [weak harness] source in
            guard source == "EN", let harness else { return }
            harness.actions.send(.resume(request))
            harness.actions.send(.resume(request))
        }
        harness.actions.send(.resume(request))

        XCTAssertEqual(harness.selected, ["ZH", "EN"])
        XCTAssertEqual(harness.state.pendingSelections.last?.allowsLateCorrection, false)
    }

    private func pendingNoOpHarness() -> AutomaticHarness {
        let harness = AutomaticHarness(rules: ["A": "ZH", "B": "EN"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.submit("B")
        return harness
    }

    func testContextEdgeAcknowledgingPreviousRequestStillSchedulesItsOwnTarget() {
        let harness = AutomaticHarness(rules: ["B": "FR", "C": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("B")
        harness.actual = "FR"
        harness.submit("C")

        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testOldAcknowledgementCannotOverrideAnEditedRule() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.rules["A"] = "DE"
        harness.submit("A")
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.actual = "FR"
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testTimerWithRevokedOwnerCannotSwitchAfterAnUnreportedChoice() {
        let harness = AutomaticHarness(rules: ["A": "DE", "B": "FR"])
        harness.submit("A")
        harness.submit("B")
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.focus = { .revoked }
        harness.actual = "ZH"
        harness.clock.advance(by: 0.13)
        XCTAssertEqual(harness.selected, ["DE"])
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.state.inputSource, "ZH")
    }

    func testPendingDeadlineReadsActualBeforeApplyingWhenNotificationIsMissing() {
        let harness = AutomaticHarness(rules: ["A": "DE", "B": "FR"])
        harness.submit("A")
        harness.submit("B")
        harness.actual = "ZH"

        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["DE"])
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.actualSource, "ZH")
    }

    func testIdleNewContextStillAppliesRuleAfterAnExternalSourceChange() {
        let harness = AutomaticHarness(rules: ["B": "FR"])
        harness.submit("A")
        harness.actual = "ZH"
        harness.clock.advance(by: 1)
        harness.submit("B")

        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.state.appKind, "B")
    }

    func testNoOpContextDoesNotDelayTheFirstActualSelectionOrResolveRulesTwice() {
        let harness = AutomaticHarness(rules: ["B": "FR"])
        harness.submit("A")
        harness.submit("B")

        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.ruleLookups, ["A", "B"])
        XCTAssertEqual(harness.clock.scheduledCount, 0)
    }

    func testNewNoOpContextImmediatelyCancelsAnOlderPendingSelection() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE", "C": "FR"])
        harness.submit("A")
        harness.submit("B")
        XCTAssertTrue(harness.gate.hasPendingContext)
        harness.submit("C")

        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.clock.scheduledCount, 0)
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.ruleLookups, ["A", "B", "C"])
    }

    func testConfirmedRequestDoesNotHideManualSwitchBackToItsOriginalSource() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.actual = "FR"
        harness.observeNotification()
        harness.actual = "EN"
        harness.observeNotification()
        XCTAssertEqual(harness.state.actualSource, "EN")

        harness.clock.advance(by: 0.12)
        harness.selectionTakesEffect = true
        harness.submit("B")
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE", "FR"])
        XCTAssertEqual(harness.actual, "FR")
    }

    func testUnreportedManualChangeAtAnAppEdgeCannotReplaceTheFixedRule() {
        let h = AutomaticHarness(rules: ["A": "EN", "B": "FR"])
        h.submit("A")
        h.actual = "ZH"
        h.submit("B")
        h.observeNotification()
        h.clock.advance(by: 0.15)
        h.submit("A")
        XCTAssertEqual(h.selected, ["FR", "EN"])
        XCTAssertEqual(h.actual, "EN")
    }

    func testExpiredIntentDoesNotSuppressAUsersLaterMatchingSourceChoice() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.submit("B")
        harness.clock.advance(by: 2)
        harness.actual = "FR"
        harness.observeNotification()

        XCTAssertEqual(harness.state.actualSource, "FR")
        XCTAssertEqual(harness.selected, ["FR"], "Expiration must not retry the old request")
    }

    func testLosingContextRetiresIntentAfterALateCompletion() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.gate.cancelPending()
        harness.actions.send(.contextObserved(nil))
        harness.actual = "FR"
        harness.observeNotification()
        harness.actual = "ZH"
        harness.observeNotification()

        XCTAssertNil(harness.state.appKind)
        XCTAssertNil(harness.state.pendingSelections.last)
        XCTAssertEqual(harness.selected, ["FR"])
    }

    func testSelectingCurrentActualSourceSkipsSystemSelection() {
        var requests: [String] = []
        let accepted = InputSourceVM.selectIfNeeded(
            "EN",
            readActual: { "EN" },
            performSelection: { requests.append($0); return .rejected(-50) }
        )

        XCTAssertEqual(accepted, .unchanged)
        XCTAssertTrue(requests.isEmpty)
    }

    func testSelectionRechecksActualAfterTheUserManuallyChangesSource() {
        var actual = "EN"
        var requests: [String] = []
        func select() -> InputSelectionResult {
            InputSourceVM.selectIfNeeded(
                "ZH",
                readActual: { actual },
                performSelection: {
                    requests.append($0)
                    actual = $0
                    return .accepted
                }
            )
        }

        XCTAssertEqual(select(), .accepted)
        XCTAssertEqual(select(), .unchanged)
        actual = "EN"
        XCTAssertEqual(select(), .accepted)

        XCTAssertEqual(requests, ["ZH", "ZH"])
        XCTAssertEqual(actual, "ZH")
    }

    func testSelectionDoesNotCollapseDistinctModesOfTheSameSource() {
        struct Source: Equatable {
            let sourceID: String
            let modeID: String
        }
        let actual = Source(sourceID: "input-method", modeID: "Latin")
        let requested = Source(sourceID: "input-method", modeID: "Chinese")
        var requests: [Source] = []
        let accepted = InputSourceVM.selectIfNeeded(
            requested,
            readActual: { actual },
            performSelection: { requests.append($0); return .accepted }
        )

        XCTAssertEqual(accepted, .accepted)
        XCTAssertEqual(requests, [requested])
    }

    func testSelectionPropagatesSystemRejection() {
        let accepted = InputSourceVM.selectIfNeeded(
            "ZH",
            readActual: { "EN" },
            performSelection: { _ in .rejected(-50) }
        )

        XCTAssertEqual(accepted, .rejected(-50))
    }

    func testNavigationReconcilesExternalSourceBeforeNotification() {
        let before = browserContext(path: "before")
        let after = browserContext(path: "after")
        XCTAssertFalse(before.isSameAppOrWebsite(with: after, detectAddressBar: true))
        let harness = Harness(context: before)

        harness.actual = "RU"
        harness.actions.send(.appChanged(after))
        harness.actions.send(.inputSourceChanged("RU"))
        harness.actions.send(.inputSourceChanged("RU"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .system])
        XCTAssertEqual(harness.state.appKind?.getBrowserInfo()?.url, after.getBrowserInfo()?.url)
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testNavigationWithUnchangedSourceDoesNotReportSystemChange() {
        let harness = Harness(context: browserContext(path: "before"))

        harness.actions.send(.appChanged(browserContext(path: "after")))
        harness.actions.send(.inputSourceChanged("EN"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "EN"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .noChanges])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testObservationBeforeNavigationReportsSystemChangeOnlyOnce() {
        let harness = Harness(context: browserContext(path: "before"))

        harness.actual = "RU"
        harness.actions.send(.inputSourceChanged("RU"))
        harness.actions.send(.appChanged(browserContext(path: "after")))
        harness.actions.send(.inputSourceChanged("RU"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU", "RU"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .system, .noChanges])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testMatchingLiveRuleSkipsSelectionEvenWhenStoredSourceDiffers() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.actual = "RU"
        harness.rule = ("RU", .specified)

        harness.actions.send(.appChanged(browserContext(path: "after")))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .noChanges)
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testAcceptedSelectionThatDoesNotTakeEffectReconcilesRepeatedActualSource() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()
        harness.rule = ("FR", .specified)
        harness.selectionTakesEffect = false

        // An accepted selection may not take effect while macOS continues
        // reporting the previous source. Correct the optimistic display once.
        harness.actions.send(.appChanged(browserContext(path: "after")))
        XCTAssertEqual(harness.state.inputSource, "FR")
        harness.observe()

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "FR", "EN"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["FR"])
    }

    func testAsynchronousConfirmationDoesNotRepeatSelection() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.selectionTakesEffect = false
        harness.rule = ("FR", .specified)
        harness.actions.send(.appChanged(browserContext(path: "after")))
        harness.actual = "FR"
        harness.observe()
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.selected, ["FR"])
    }

    func testRejectedSelectionNeverPublishesTheRequestedSource() {
        let harness = Harness(context: browserContext(path: "before"))
        let after = browserContext(path: "after")
        harness.rule = ("FR", .specified)
        harness.selectionAccepted = false

        harness.actions.send(.appChanged(after))
        harness.observe()

        XCTAssertEqual(harness.state.appKind?.getBrowserInfo()?.url, after.getBrowserInfo()?.url)
        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "EN"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .noChanges)
        XCTAssertEqual(harness.selected, ["FR"])
    }

    func testRejectedSelectionReconcilesAnUnobservedExternalChangeImmediately() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.actual = "ZH"
        harness.rule = ("FR", .specified)
        harness.selectionAccepted = false

        harness.actions.send(.appChanged(browserContext(path: "after")))

        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertFalse(harness.published.contains { $0.inputSource == "FR" })
    }

    func testRejectedRuleCanBeAppliedOnTheNextAppActivation() {
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "ZH"
        let rules = ["A": "EN", "B": "ZH"]
        var accepted = false
        var requests: [String] = []
        var state = SourceReconciliationCore.Snapshot(
            appKind: "B", inputSource: actual, inputSourceChangeReason: Reason.noChanges
        )
        let subscription = SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: state,
            dependencies: {
                SourceReconciliationCore.Dependencies(
                    readActual: { actual },
                    rule: { context in rules[context].map { ($0, Reason.specified) } },
                    select: { source, _, _, _ in
                        requests.append(source)
                        if accepted { actual = source }
                        return accepted ? .accepted : .rejected(-50)
                    },
                    noChanges: Reason.noChanges,
                    system: Reason.system
                )
            },
            sameContext: ==
        ).sink { state = $0 }
        defer { subscription.cancel() }

        actions.send(.start)
        actions.send(.appChanged("A"))
        actions.send(.inputSourceChanged(actual))
        XCTAssertEqual(state.inputSource, "ZH")

        actions.send(.appChanged("B"))
        accepted = true
        actions.send(.appChanged("A"))

        XCTAssertEqual(requests, ["EN", "EN"])
        XCTAssertEqual(state.appKind, "A")
        XCTAssertEqual(state.inputSource, "EN")
    }

    func testRejectedSelectionObservesAThirdSourceAndRetainsTheOriginalRule() {
        let harness = AutomaticHarness(rules: ["A": "EN", "B": "FR"])
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "ZH"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.selected, ["FR"])

        harness.selectionAccepted = true
        harness.readbackAfterSelection = nil
        harness.clock.advance(by: 0.12)
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.submit("B")

        XCTAssertEqual(harness.selected, ["FR", "EN", "FR"])
        XCTAssertEqual(harness.actual, "FR")
    }

    func testRejectedReadbackOfAnOlderRequestRetainsTheNewContext() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "FR"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.appKind, "B")
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testRejectedReadbackOfAnOlderRequestCannotOverrideAnEditedRule() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.rules["A"] = "DE"
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "FR"

        harness.submit("A")
        harness.observeNotification()

        harness.clock.advance(by: 0.12)
        harness.selectionAccepted = true
        harness.selectionTakesEffect = true
        harness.readbackAfterSelection = nil
        harness.submit("A")

        XCTAssertEqual(harness.selected, ["FR", "DE", "DE"])
        XCTAssertEqual(harness.actual, "DE")
    }

    func testRejectedReadbackCanAcknowledgeTheStillExpectedOriginalRequest() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "FR"

        harness.submit("A")
        harness.observeNotification()

        // The optimistic and confirmed visible sources are identical. The
        // deduplicated publisher need not emit the intermediate readback.
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.selected, ["FR", "FR"])
        XCTAssertNil(harness.lastExternalOwner)
        harness.actual = "IT"
        harness.observeNotification()
        XCTAssertEqual(harness.lastExternalOwner, "A")
        XCTAssertEqual(harness.state.actualSource, "IT")
    }

    func testRejectedReadbackDoesNotReuseAnIntentRetiredByTheContextEdgeRead() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        // This real observation retires A's pending request before selection.
        harness.actual = "ZH"
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "FR"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testRejectedReadbackDoesNotAttributeARequestThatExpiresDuringSelection() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.9)
        harness.selectionAccepted = false
        harness.readbackAfterSelection = "FR"
        harness.selectionDuration = 0.2

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.actualSource, "FR")
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testAcceptedReadbackOfAnOlderRequestRetainsTheNewRule() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = "FR"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.appKind, "B")
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.selected, ["FR", "DE"])

        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = nil
        harness.selectionTakesEffect = true
        harness.submit("B")

        XCTAssertEqual(harness.selected, ["FR", "DE", "DE"])
        XCTAssertEqual(harness.actual, "DE")
    }

    func testAcceptedReadbackOfAnOlderRequestCannotOverrideAnEditedRule() {
        let harness = AutomaticHarness(rules: ["A": "FR"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.rules["A"] = "DE"
        harness.readbackAfterSelection = "FR"

        harness.submit("A")
        harness.observeNotification()

        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = nil
        harness.selectionTakesEffect = true
        harness.submit("A")

        XCTAssertEqual(harness.selected, ["FR", "DE", "DE"])
        XCTAssertEqual(harness.actual, "DE")
    }

    func testAcceptedRequestAfterAnOlderReadbackConfirmsInItsOriginalContext() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = "FR"
        harness.submit("B")

        harness.actual = "DE"
        harness.observeNotification()

        XCTAssertEqual(harness.state.actualSource, "DE")
        XCTAssertEqual(harness.state.inputSource, "DE")
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testAcceptedRequestAfterAnOlderReadbackDoesNotCancelTheNextPendingContext() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE", "C": "IT"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = "FR"
        harness.submit("B")
        harness.submit("C")
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.actual = "DE"
        harness.observeNotification()

        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.state.inputSource, "DE")
        XCTAssertTrue(harness.gate.hasPendingContext, "An automatic completion must leave C's deferred request intact")

        harness.readbackAfterSelection = nil
        harness.selectionTakesEffect = true
        harness.clock.advance(by: 0.12)

        XCTAssertEqual(harness.selected, ["FR", "DE", "IT"])
        XCTAssertEqual(harness.actual, "IT")
    }

    func testAcceptedReadbackOfAThirdSourceRemainsAnExternalChange() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.readbackAfterSelection = "ZH"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.actualSource, "ZH")
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertNil(harness.state.pendingSelections.last)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testAcceptedReadbackDoesNotReuseAnIntentRetiredByTheContextEdgeRead() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.12)
        harness.actual = "ZH"
        harness.readbackAfterSelection = "FR"

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertNil(harness.state.pendingSelections.last)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testAcceptedReadbackDoesNotAttributeARequestThatExpiresDuringSelection() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.submit("A")
        harness.clock.advance(by: 0.9)
        harness.readbackAfterSelection = "FR"
        harness.selectionDuration = 0.2

        harness.submit("B")
        harness.observeNotification()

        XCTAssertEqual(harness.state.actualSource, "FR")
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertNil(harness.state.pendingSelections.last)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testManualSourceObservationDoesNotSelectAgain() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()

        harness.actual = "ZH"
        harness.observe()
        harness.observe()

        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testPublishedFeedbackWaitsUntilCurrentAssignmentFinishes() {
        let harness = Harness(context: browserContext(path: "before"))
        var callbacks: [String] = []
        let subscription = harness.$state.dropFirst().sink { snapshot in
            callbacks.append("begin \(snapshot.inputSource)")
            if snapshot.inputSource == "RU" {
                harness.actions.send(.inputSourceChanged("UA"))
            }
            callbacks.append("end \(snapshot.inputSource)")
        }
        defer { subscription.cancel() }

        harness.rule = ("RU", .specified)
        harness.actions.send(.appChanged(browserContext(path: "after")))

        XCTAssertEqual(callbacks, ["begin RU", "end RU", "begin UA", "end UA"])
        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU", "UA"])
        XCTAssertEqual(harness.state.inputSource, "UA")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["RU"])
    }

    /// These gate-only fixtures model a context that always needs a real
    /// selection. Integration fixtures below resolve no-op contexts first.
    private func selectionGate<Context>(
        for _: Context.Type,
        now: @escaping () -> TimeInterval,
        schedule: @escaping SourceReconciliationCore.AutomaticContextGate<Context>.Schedule,
        observeDeferred: @escaping (Context) -> Void,
        apply: @escaping (Context) -> Void
    ) -> SourceReconciliationCore.AutomaticContextGate<Context> {
        weak var weakGate: SourceReconciliationCore.AutomaticContextGate<Context>?
        let gate = SourceReconciliationCore.AutomaticContextGate<Context>(
            now: now, schedule: schedule,
            apply: { context in
                guard let gate = weakGate else { return }
                if gate.deferSelectionIfNeeded(context) {
                    observeDeferred(context)
                    return
                }
                gate.recordSelectionAttempt()
                apply(context)
            }
        )
        weakGate = gate
        return gate
    }

    private func browserContext(path: String) -> AppKind {
        .browser(
            app: NSRunningApplication.current,
            info: (
                url: URL(string: "https://example.com/\(path)"),
                rule: nil,
                isFocusedOnAddressBar: false,
                isRuleLookupComplete: true
            )
        )
    }

    private final class LifetimeProbe {
        let id: Int
        init(id: Int) { self.id = id }
    }

    private final class WeakLifetimeProbe {
        weak var value: LifetimeProbe?
        init(_ value: LifetimeProbe) { self.value = value }
    }

    @MainActor
    private final class GateClock {
        private struct Work {
            let deadline: TimeInterval
            let action: @MainActor @Sendable () -> Void
        }
        var now: TimeInterval = 0
        private var nextID = 0
        private var work: [Int: Work] = [:]
        private(set) var maximumScheduledCount = 0
        private(set) var lastCallback: (@MainActor @Sendable () -> Void)?
        var scheduledCount: Int { work.count }

        func schedule(after delay: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
            nextID += 1
            let id = nextID
            work[id] = Work(deadline: now + delay, action: action)
            lastCallback = action
            maximumScheduledCount = max(maximumScheduledCount, work.count)
            return AnyCancellable { [weak self] in self?.work.removeValue(forKey: id) }
        }

        func advance(by duration: TimeInterval) {
            let target = now + duration
            while let next = work.min(by: { $0.value.deadline < $1.value.deadline }),
                  next.value.deadline <= target {
                work.removeValue(forKey: next.key)
                now = next.value.deadline
                next.value.action()
            }
            now = max(now, target)
        }
    }

    @MainActor
    private final class AutomaticHarness {
        let clock = GateClock()
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var rules: [String: String]
        var foreground: String?
        var lastExternalOwner: String?
        var actual = "EN"
        var directReads = 0
        var missingRead: Int?
        var alwaysMissing = false
        var sourcesReady = true
        var selectionTakesEffect = true
        var selectionAccepted = true
        var readbackAfterSelection: String?
        var selectionDuration: TimeInterval = 0
        var resolutionDuration: TimeInterval = 0
        var attemptTimes: [TimeInterval] = []
        var rejectionStatus: OSStatus = -50
        var focus: () -> SelectionAuthorization = { .allowed }
        var duringResolution: () -> Void = {}
        var awaitingPage = false
        var selected: [String] = []
        var ruleLookups: [String] = []
        var beforeRuleLookup: (String) -> Void = { _ in }
        var onSelection: (String) -> Void = { _ in }
        var automaticallyEnqueuesCorrections = true
        var correctionRequests: [SourceReconciliationCore.AutomaticRequest<String, String>] = []
        @Published private(set) var state = SourceReconciliationCore.Snapshot(
            appKind: "A", inputSource: "EN", inputSourceChangeReason: Reason.noChanges
        )
        lazy var gate = SourceReconciliationCore.AutomaticContextGate<SourceReconciliationCore.Action<String, String>>(
            now: { [weak self] in self?.clock.now ?? 0 }, schedule: { [clock] delay, action in clock.schedule(after: delay, action: action) },
            awaitingPage: { [weak self] in self?.awaitingPage == true },
            apply: { [weak self] in _ = self?.actions.send($0) }
        )

        init(rules: [String: String]) {
            self.rules = rules
            SourceReconciliationCore.states(
                actions: actions.publisher, initial: state,
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return SourceReconciliationCore.Dependencies(
                        readActual: {
                            self.directReads += 1
                            return self.alwaysMissing || self.missingRead == self.directReads ? nil : self.actual
                        },
                        sourcesReady: { self.sourcesReady },
                        rule: { context in
                            self.beforeRuleLookup(context)
                            self.ruleLookups.append(context)
                            let source = self.rules[context]
                            return source.map { ($0, Reason.specified) }
                        },
                        select: { source, _, _, authorize in
                            InputSourceVM.selectIfNeeded(
                                source, readActual: { self.actual },
                                performSelection: { source in
                                    InputSourceSwitcher.selectResolvedInputSource(
                                        resolve: {
                                            self.clock.now += self.resolutionDuration
                                            self.duringResolution()
                                            return source
                                        },
                                        authorizeSelection: authorize,
                                        onSelectionAttempt: { self.gate.recordSelectionAttempt() },
                                        select: { source in
                                            self.selected.append(source)
                                            self.attemptTimes.append(self.clock.now)
                                            self.onSelection(source)
                                            self.clock.now += self.selectionDuration
                                            if let readback = self.readbackAfterSelection {
                                                self.actual = readback
                                            } else if self.selectionAccepted && self.selectionTakesEffect {
                                                self.actual = source
                                            }
                                            return self.selectionAccepted ? .accepted : .rejected(self.rejectionStatus)
                                        }
                                    )
                                }
                            )
                        },
                        noChanges: Reason.noChanges, system: Reason.system,
                        gate: self.gate,
                        didObserveExternalChange: { _, owner in self.lastExternalOwner = owner },
                        now: { self.clock.now },
                        enqueueLateCorrection: { request in
                            self.correctionRequests.append(request)
                            if self.automaticallyEnqueuesCorrections {
                                self.actions.send(.resume(request))
                            }
                        },
                        selectionFocus: { _ in self.focus() },
                        observedOwner: { self.foreground ?? $0 }
                    )
                }, sameContext: ==
            ).assign(to: &$state)
            actions.send(.start)
        }

        func submit(_ context: String) {
            gate.submit(.appChanged(context))
        }

        func observeNotification() {
            actions.send(.inputSourceChanged(actual))
        }
    }

    @MainActor
    private final class Harness {
        let actions = SourceReconciliationCore.SerializedActionRelay<Action>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "EN"
        var rule: (inputSource: String, reason: Reason)?
        var selectionAccepted = true
        var selectionTakesEffect = true
        var selected: [String] = []
        var published: [Snapshot] = []
        @Published private(set) var state: Snapshot
        private let tokens = PassthroughSubject<Void, Never>()
        private var observations: AnyCancellable?

        init(context: AppKind) {
            state = Snapshot(appKind: context, inputSource: "EN", inputSourceChangeReason: .noChanges)
            SourceReconciliationCore.states(
                actions: actions.publisher,
                initial: state,
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return SourceReconciliationCore.Dependencies(
                        readActual: { self.actual },
                        rule: { _ in self.rule },
                        select: { source, _, _, _ in
                            self.selected.append(source)
                            if self.selectionAccepted, self.selectionTakesEffect { self.actual = source }
                            return self.selectionAccepted ? .accepted : .rejected(-50)
                        },
                        noChanges: .noChanges,
                        system: .system
                    )
                },
                sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
            )
            .handleEvents(receiveOutput: { [weak self] in self?.published.append($0) })
            .assign(to: &$state)
            observations = SourceReconciliationCore.observations(
                tokens: tokens.eraseToAnyPublisher(),
                readActual: { [unowned self] in self.actual },
                observed: { _ in }
            )
            .sink { [weak self] in _ = self?.actions.send(.inputSourceChanged($0)) }
            actions.send(.start)
        }

        func observe() {
            tokens.send(())
        }
    }
}
