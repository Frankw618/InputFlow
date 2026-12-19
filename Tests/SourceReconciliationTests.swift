import AppKit
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class SourceReconciliationTests: XCTestCase {
    private enum Reason: Equatable {
        case noChanges, system, specified
    }

    private typealias Action = SourceReconciliationCore.Action<AppKind, String>
    private typealias Snapshot = SourceReconciliationCore.Snapshot<AppKind, String, Reason>

    func testAutomaticGateRetainsOnlyLatestPendingContextAndReleasesItOnCancellation() {
        let clock = GateClock()
        var probes: [WeakLifetimeProbe] = []
        let gate = SourceReconciliationCore.AutomaticContextGate<LifetimeProbe>(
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

    func testLostApplicationContextDoesNotOverwritePreviousApplicationsHistory() {
        let harness = AutomaticHarness(rules: [:])
        harness.gate.submit("A")
        XCTAssertEqual(harness.history["A"], "EN")

        harness.actions.send(.contextObserved(nil))
        harness.actual = "ZH"
        harness.observeNotification()

        XCTAssertNil(harness.state.appKind)
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.history["A"], "EN")
    }

    func testAutomaticBurstAppliesFirstAndLatestWithOnePendingTimer() {
        let clock = GateClock()
        var applied: [Int] = []
        var observed: [Int] = []
        let gate = SourceReconciliationCore.AutomaticContextGate<Int>(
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
        let gate = SourceReconciliationCore.AutomaticContextGate<Int>(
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
        let gate = SourceReconciliationCore.AutomaticContextGate<String>(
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
        let gate = SourceReconciliationCore.AutomaticContextGate<Int>(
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
        let gate = SourceReconciliationCore.AutomaticContextGate<Int>(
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
        var gate: SourceReconciliationCore.AutomaticContextGate<Int>? = .init(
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

    func testRepeatedSourceObservationKeepsPendingButAnyRealChangeCancelsIt() {
        let clock = GateClock()
        let actualSources = SourceReconciliationCore.ActualSourceTracker(initial: "EN")
        var applied: [String] = []
        let gate = SourceReconciliationCore.AutomaticContextGate<String>(
            now: { clock.now }, schedule: clock.schedule,
            observeDeferred: { _ in }, apply: { applied.append($0) }
        )
        gate.submit("first")
        gate.submit("latest")
        _ = actualSources.observe("EN") { gate.cancelPending() }
        clock.advance(by: 0.12)
        XCTAssertEqual(applied, ["first", "latest"])

        gate.submit("pending")
        // TIS does not distinguish a manual change from an old automatic
        // request completing late. Either takes precedence over pending work.
        _ = actualSources.observe("ZH") { gate.cancelPending() }
        clock.advance(by: 0.12)
        XCTAssertEqual(applied, ["first", "latest"])
        XCTAssertFalse(gate.hasPendingContext)
    }

    func testDeferredContextReceivesManualChangesWithoutCachingItsAutomaticTarget() {
        let harness = AutomaticHarness(rules: ["B": "FR", "C": "FR"])
        harness.gate.submit("A")
        harness.gate.submit("B")
        harness.gate.submit("C")
        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertTrue(harness.selected.isEmpty)
        XCTAssertNil(harness.history["B"])
        XCTAssertNil(harness.history["C"])

        harness.actual = "ZH"
        harness.observeNotification()
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.history["C"], "ZH")
        harness.clock.advance(by: 0.12)
        XCTAssertTrue(harness.selected.isEmpty, "Pending automatic defaults must not undo a source change")
        XCTAssertEqual(harness.history["A"], "EN")
        XCTAssertNil(harness.history["B"])
    }

    func testContextReadDetectsSourceChangeBeforeItsNotification() {
        let harness = AutomaticHarness(rules: ["B": "FR", "C": "FR"])
        harness.gate.submit("A")
        harness.gate.submit("B")
        harness.actual = "ZH"
        harness.gate.submit("C")
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertFalse(harness.gate.hasPendingContext)

        harness.observeNotification()
        harness.clock.advance(by: 0.12)
        XCTAssertTrue(harness.selected.isEmpty)
        XCTAssertEqual(harness.state.appKind, "C")
        XCTAssertEqual(harness.state.inputSource, "ZH")
    }

    func testSynchronousSelectionUpdatesActualBaselineBeforeNextPendingContext() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.gate.submit("A")
        XCTAssertEqual(harness.actual, "FR")
        harness.gate.submit("B")
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
        XCTAssertEqual(harness.actual, "DE")
    }

    func testOptimisticSelectionDoesNotMakeUnchangedActualSampleCancelPending() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.gate.submit("A")
        XCTAssertEqual(harness.state.inputSource, "FR")
        XCTAssertEqual(harness.actual, "EN")
        harness.gate.submit("B")
        harness.observeNotification()
        XCTAssertTrue(harness.gate.hasPendingContext)

        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR", "DE"])
    }

    func testOldAsynchronousSelectionCompletingCancelsNewPendingRequest() {
        let harness = AutomaticHarness(rules: ["A": "FR", "B": "DE"])
        harness.selectionTakesEffect = false
        harness.gate.submit("A")
        harness.gate.submit("B")

        // A's late completion has no provenance in TIS. Conservatively treat
        // it like any real source change instead of forcing another request.
        harness.actual = "FR"
        harness.observeNotification()
        harness.clock.advance(by: 0.12)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.state.inputSource, "FR")
    }

    func testPendingDeadlineReadsActualBeforeApplyingWhenNotificationIsMissing() {
        let harness = AutomaticHarness(rules: ["B": "FR"])
        harness.gate.submit("A")
        harness.gate.submit("B")
        harness.actual = "ZH"

        harness.clock.advance(by: 0.12)
        XCTAssertTrue(harness.selected.isEmpty)
        XCTAssertFalse(harness.gate.hasPendingContext)
        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.history["B"], "ZH")
    }

    func testIdleNewContextStillAppliesRuleAfterAnExternalSourceChange() {
        let harness = AutomaticHarness(rules: ["B": "FR"])
        harness.gate.submit("A")
        harness.actual = "ZH"
        harness.clock.advance(by: 1)
        harness.gate.submit("B")

        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.actual, "FR")
        XCTAssertEqual(harness.state.appKind, "B")
    }

    func testSelectingCurrentActualSourceSkipsSystemSelection() {
        var requests: [String] = []
        let accepted = InputSourceVM.selectIfNeeded(
            "EN",
            readActual: { "EN" },
            performSelection: { requests.append($0); return false }
        )

        XCTAssertTrue(accepted)
        XCTAssertTrue(requests.isEmpty)
    }

    func testSelectionRechecksActualAfterTheUserManuallyChangesSource() {
        var actual = "EN"
        var requests: [String] = []
        func select() -> Bool {
            InputSourceVM.selectIfNeeded(
                "ZH",
                readActual: { actual },
                performSelection: {
                    requests.append($0)
                    actual = $0
                    return true
                }
            )
        }

        XCTAssertTrue(select())
        XCTAssertTrue(select())
        actual = "EN"
        XCTAssertTrue(select())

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
            performSelection: { requests.append($0); return true }
        )

        XCTAssertTrue(accepted)
        XCTAssertEqual(requests, [requested])
    }

    func testSelectionPropagatesSystemRejection() {
        let accepted = InputSourceVM.selectIfNeeded(
            "ZH",
            readActual: { "EN" },
            performSelection: { _ in false }
        )

        XCTAssertFalse(accepted)
    }

    func testNavigationReconcilesExternalSourceBeforeNotification() {
        let before = browserContext(path: "before")
        let after = browserContext(path: "after")
        XCTAssertEqual(before.getId(), after.getId())
        XCTAssertFalse(before.isSameAppOrWebsite(with: after, detectAddressBar: true))
        let harness = Harness(context: before)

        harness.actual = "RU"
        harness.actions.send(.appChanged(after))
        harness.actions.send(.inputSourceChanged("RU"))
        harness.actions.send(.inputSourceChanged("RU"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .system])
        XCTAssertEqual(harness.state.appKind?.getBrowserInfo()?.url, after.getBrowserInfo()?.url)
        XCTAssertEqual(harness.cached, ["RU"])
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
        XCTAssertEqual(harness.cached, ["RU"])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testAcceptedSelectionThatDoesNotTakeEffectReconcilesRepeatedActualSource() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()
        harness.rule = ("FR", .specified)

        // An accepted selection may not take effect while macOS continues
        // reporting the previous source. That repeated observation must repair
        // the optimistic state and cache rather than being filtered upstream.
        harness.actions.send(.appChanged(browserContext(path: "after")))
        XCTAssertEqual(harness.state.inputSource, "FR")
        harness.observe()

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "FR", "EN"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.cached, ["FR", "EN"])
    }

    func testRejectedSelectionNeverPublishesOrCachesTheRequestedSource() {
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
        XCTAssertTrue(harness.cached.isEmpty)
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
        XCTAssertTrue(harness.cached.isEmpty)
        XCTAssertFalse(harness.published.contains { $0.inputSource == "FR" })
    }

    func testRejectedRestorePreservesHistoryForTheNextAppActivation() {
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "ZH"
        var history = ["A": "EN", "B": "ZH"]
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
                    rule: { context in history[context].map { ($0, Reason.specified) } },
                    select: { source, _ in
                        requests.append(source)
                        if accepted { actual = source }
                        return accepted
                    },
                    cache: { context, source in history[context] = source },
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
        XCTAssertEqual(history, ["A": "EN", "B": "ZH"])

        actions.send(.appChanged("B"))
        accepted = true
        actions.send(.appChanged("A"))

        XCTAssertEqual(requests, ["EN", "EN"])
        XCTAssertEqual(state.appKind, "A")
        XCTAssertEqual(state.inputSource, "EN")
        XCTAssertEqual(history, ["A": "EN", "B": "ZH"])
    }

    func testManualSourceObservationUpdatesCacheWithoutSelectingAgain() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()

        harness.actual = "ZH"
        harness.observe()
        harness.observe()

        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.cached, ["ZH"])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testAppNavigationRestoresTheManuallyChosenSource() {
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "EN"
        var history = ["A": "EN", "B": "FR"]
        var selected: [String] = []
        var current = SourceReconciliationCore.Snapshot(
            appKind: "A", inputSource: "EN", inputSourceChangeReason: Reason.noChanges
        )
        let subscription = SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: current,
            dependencies: {
                SourceReconciliationCore.Dependencies(
                    readActual: { actual },
                    rule: { context in history[context].map { ($0, Reason.specified) } },
                    select: { source, _ in
                        actual = source
                        selected.append(source)
                        return true
                    },
                    cache: { context, source in history[context] = source },
                    noChanges: Reason.noChanges,
                    system: Reason.system
                )
            },
            sameContext: ==
        )
        .sink { current = $0 }
        defer { subscription.cancel() }

        actions.send(.start)
        actual = "ZH"
        actions.send(.inputSourceChanged(actual))
        actions.send(.appChanged("B"))
        actions.send(.appChanged("A"))

        XCTAssertEqual(selected, ["FR", "ZH"])
        XCTAssertEqual(history, ["A": "ZH", "B": "FR"])
        XCTAssertEqual(current.appKind, "A")
        XCTAssertEqual(current.inputSource, "ZH")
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
        XCTAssertEqual(harness.cached, ["RU", "UA"])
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
            let action: @MainActor () -> Void
        }
        var now: TimeInterval = 0
        private var nextID = 0
        private var work: [Int: Work] = [:]
        private(set) var maximumScheduledCount = 0
        private(set) var lastCallback: (@MainActor () -> Void)?
        var scheduledCount: Int { work.count }

        func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> AnyCancellable {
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
            now = target
        }
    }

    @MainActor
    private final class AutomaticHarness {
        let clock = GateClock()
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        private let actualSources = SourceReconciliationCore.ActualSourceTracker(initial: "EN")
        private let rules: [String: String]
        var actual = "EN"
        var selectionTakesEffect = true
        var history: [String: String] = [:]
        var selected: [String] = []
        @Published private(set) var state = SourceReconciliationCore.Snapshot(
            appKind: "A", inputSource: "EN", inputSourceChangeReason: Reason.noChanges
        )
        lazy var gate = SourceReconciliationCore.AutomaticContextGate<String>(
            now: { [weak self] in self?.clock.now ?? 0 }, schedule: clock.schedule,
            observeDeferred: { [weak self] in _ = self?.actions.send(.contextObserved($0)) },
            beforeApplyingPending: { [weak self] in self?.observeNotification() },
            apply: { [weak self] in _ = self?.actions.send(.appChanged($0)) }
        )

        init(rules: [String: String]) {
            self.rules = rules
            SourceReconciliationCore.states(
                actions: actions.publisher, initial: state,
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return SourceReconciliationCore.Dependencies(
                        readActual: { self.readActual() },
                        rule: { self.rules[$0].map { ($0, Reason.specified) } },
                        select: { source, _ in
                            self.selected.append(source)
                            if self.selectionTakesEffect { self.actual = source }
                            // Match runtime: sample the actual result even if
                            // the accepted request has not taken effect yet.
                            _ = self.readActual()
                            return true
                        },
                        cache: { self.history[$0] = $1 },
                        noChanges: Reason.noChanges, system: Reason.system
                    )
                }, sameContext: ==
            ).assign(to: &$state)
            actions.send(.start)
        }

        private func readActual() -> String {
            actualSources.observe(actual) { gate.cancelPending() }
        }

        func observeNotification() {
            actions.send(.inputSourceChanged(readActual()))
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
        var selected: [String] = []
        var cached: [String] = []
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
                        select: { source, _ in
                            self.selected.append(source)
                            return self.selectionAccepted
                        },
                        cache: { _, source in self.cached.append(source) },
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
