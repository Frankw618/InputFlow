import AppKit
import AXSwift
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class PanelExitTests: XCTestCase {
    private typealias Monitor = PanelExitObserver<String, Int>
    private typealias Snapshot = PanelWindowSnapshot
    private typealias Focus = PanelFocus<Int>
    private static let frame = CGRect(x: 604, y: 256, width: 520, height: 141)
    private static let expanded = CGRect(x: 0, y: 33, width: 1728, height: 1084)

    private static func window(_ id: UInt32 = 10, _ alpha: Double = 1, _ bounds: CGRect = frame) -> Snapshot.Window {
        .init(id: id, frame: bounds, alpha: alpha)
    }

    @MainActor
    private final class Fixture {
        var now = 0.0
        var tasks: [Int: (time: Double, action: () -> Void)] = [:]
        var nextID = 0
        var peakTasks = 0
        var reads = 0
        var sourceReads = 0
        var callback: ((Snapshot?) -> Void)?
        var blocked = false
        var source: String? = "US"
        var panel = "com.apple.campo"
        let host = "underlying"
        var focus: Focus? = .init(panelWindow: 1, hostWindow: 2, frame: frame, frontmost: true)
        var snapshot: Snapshot? = .init(windows: [window()])
        var offers: [Double] = []
        var beforeAccept: () -> Void = {}
        var onAccept: (String) -> Void = { _ in }

        lazy var monitor: Monitor = Monitor(
            now: { [unowned self] in self.now },
            schedule: { [unowned self] delay, action in
                self.nextID += 1
                let id = self.nextID
                self.tasks[id] = (self.now + delay, action)
                self.peakTasks = max(self.peakTasks, self.tasks.count)
                return AnyCancellable { [weak self] in self?.tasks[id] = nil }
            },
            focus: { [unowned self] panel, host in
                panel == self.panel && host == self.host ? self.focus : nil
            },
            liveWindows: { [unowned self] _ in self.snapshot },
            source: { [unowned self] in self.sourceReads += 1; return self.source },
            scan: { [unowned self] _, _, complete in
                self.reads += 1
                let deliver: (Snapshot?) -> Void = { [unowned self] snapshot in
                    guard let snapshot, let focus = self.focus else { complete(nil); return }
                    complete(.init(windows: snapshot, frame: focus.frame, frontmost: focus.frontmost))
                }
                if self.blocked { self.callback = deliver }
                else { deliver(self.snapshot) }
            }, cancelScan: { [weak self] in self?.callback = nil },
            offer: { [unowned self] in
                self.beforeAccept()
                if case let .confirmed(owner) = self.monitor.resolve(.confirmed(self.panel), accepting: true),
                   owner == self.host {
                    self.offers.append(self.now)
                    self.onAccept(self.host)
                }
            }
        )

        func advance(_ interval: Double) {
            let end = now + interval
            while let task = tasks.min(by: { $0.value.time < $1.value.time }), task.value.time <= end {
                tasks[task.key] = nil
                // A blocked run loop delivers an overdue timer at the
                // current monotonic time, never back at its original due time.
                now = max(now, task.value.time)
                task.value.action()
            }
            now = max(now, end)
        }

        func enter() {
            monitor.enter(panel, over: host)
            advance(0.2)
        }

        func fade() {
            focus = .init(panelWindow: 1, hostWindow: 2, frame: expanded, frontmost: false)
            snapshot = .init(windows: [window(10, 0, expanded)])
            monitor.resized(panel)
        }

        func owner(allowingWrite: Bool = false) -> String? {
            let decision = monitor.resolve(.confirmed(panel), authorizing: allowingWrite)
            if case let .confirmed(value) = decision { return value }
            return nil
        }
    }

    func testOnlyThePreviouslyVisibleMatchingWindowMayProveExit() {
        XCTAssertNil(Snapshot(windows: []).visibleWindow(at: Self.frame))
        XCTAssertNil(Snapshot(windows: [Self.window(10, 0.3)]).visibleWindow(at: Self.frame))
        XCTAssertNil(Snapshot(windows: [Self.window(), Self.window(11)]).visibleWindow(at: Self.frame))
        XCTAssertEqual(Snapshot(windows: [Self.window(), Self.window(11, 1, Self.expanded)])
            .visibleWindow(at: Self.frame), 10)
        for windows: [Snapshot.Window] in [
            [], [Self.window(11, 0)], [Self.window(10, 0.5)], [Self.window(10, 0, Self.expanded)],
            [Self.window(10, 0), Self.window(12, 1, Self.expanded)],
            [Self.window(10, 0), Self.window(12, 0)]
        ] {
            XCTAssertFalse(Snapshot(windows: windows).hasFaded(10, at: Self.frame))
        }
        XCTAssertTrue(Snapshot(windows: [Self.window(10, 0.01)]).hasFaded(10, at: Self.frame))
    }

    func testWindowMetadataFailsClosedForMissingMalformedDuplicateOrExcessiveResults() {
        func row(_ id: Int, alpha: Double = 1, pid: Int = 8) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowNumber as String: NSNumber(value: id),
             kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: ["X": 604.0, "Y": 256.0, "Width": 520.0, "Height": 141.0]]
        }
        let good = row(10)
        XCTAssertEqual(Snapshot.decode([good, row(12, pid: 88)], pid: 8)?.visibleWindow(at: Self.frame), 10)
        for key in good.keys {
            var incomplete = good
            incomplete[key] = nil
            XCTAssertNil(Snapshot.decode([incomplete], pid: 8))
        }
        for rows in [[row(0)], [good, good], [row(10, alpha: .nan)], [row(10, alpha: -0.01)],
                     (1...65).map({ row($0) })] {
            XCTAssertNil(Snapshot.decode(rows, pid: 8))
        }
    }

    func testSupportedPanelResizeDoesNotPublishFocusOrCancelTheNormalConfirmation() {
        let attached = CurrentValueSubject<[String], Never>(["com.apple.campo", "com.apple.Safari"])
        let callback = PassthroughSubject<AXNotification?, Never>()
        var observed: [String] = []
        var resized: [String] = []
        var focusSignals = 0
        let token = ApplicationObservation.floatingWindowChanges(
            applications: attached.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            resized: { resized.append($0) },
            observe: { app, notifications in
                observed.append(app)
                XCTAssertTrue(notifications.contains(.windowResized))
                return callback.eraseToAnyPublisher()
            }
        ).sink { if case .event = $0 { focusSignals += 1 } }
        defer { token.cancel() }
        callback.send(.windowResized)
        XCTAssertEqual(observed, ["com.apple.campo"])
        XCTAssertEqual(resized, observed)
        XCTAssertEqual(focusSignals, 0)
        attached.send([])
        callback.send(.windowResized)
        XCTAssertEqual(resized.count, 1)
    }

    func testFastExitIsSharedByActualNonactivatingPanelsAndIsNotAnAppDefault() {
        for name in ["com.apple.campo", "com.apple.Spotlight", "com.hezongyidev.Bob",
                     "com.eusoft.eudic", "com.eusoft.eudic.LightPeek"] {
            let f = Fixture()
            f.panel = name
            XCTAssertTrue(NSApplication.isFloatingApp(name))
            f.monitor.enter(name, over: name)
            f.monitor.resized(name)
            f.advance(2)
            XCTAssertEqual(f.reads, 0, "Ordinary window for " + name)
            f.enter()
            f.monitor.resized("background")
            XCTAssertTrue(f.tasks.isEmpty)
            f.fade()
            f.advance(0.15)
            XCTAssertTrue(f.offers.isEmpty)
            f.advance(0.05)
            XCTAssertEqual(f.offers.count, 1, name)
            XCTAssertEqual(f.owner(allowingWrite: true), f.host)
            f.source = "Pinyin"
            XCTAssertEqual(f.owner(), f.host, "TIS echo must not reactivate a departing panel")
            XCTAssertNotEqual(f.owner(allowingWrite: true), f.host)
            f.advance(0.35)
            XCTAssertEqual(f.owner(), f.host)
            XCTAssertTrue(f.tasks.isEmpty)
            XCTAssertEqual(f.peakTasks, 1)
        }
    }

    func testCannotEnterOrReturnOnAnUnidentifiedWindowOrUnknownSource() {
        for scenario in ["noAX", "hidden", "notFrontmost", "noServer", "noSource", "wrongFrame", "ambiguous"] {
            let f = Fixture()
            switch scenario {
            case "noAX": f.focus = nil
            case "hidden": f.snapshot = .init(windows: [Self.window(10, 0)])
            case "notFrontmost": f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: false)
            case "noServer": f.snapshot = nil
            case "wrongFrame": f.snapshot = .init(windows: [Self.window(10, 1, Self.expanded)])
            case "ambiguous": f.snapshot = .init(windows: [Self.window(), Self.window(12)])
            case "noSource": f.source = nil
            default: XCTFail()
            }
            f.monitor.enter(f.panel, over: f.host)
            f.advance(3)
            f.fade()
            f.advance(2)
            XCTAssertTrue(f.offers.isEmpty, scenario)
            XCTAssertLessThanOrEqual(f.reads, 5)
            XCTAssertTrue(f.tasks.isEmpty)
        }
    }

    func testVisibleMenuAnimationAndOtherWindowsVetoEvenWhenAXStillReportsPanel() {
        for scenario in ["frontmost", "menu", "differentWindow", "otherWindow", "noWindow", "timeout"] {
            let f = Fixture()
            f.enter()
            f.fade()
            switch scenario {
            case "frontmost": f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.expanded, frontmost: true)
            case "menu": f.snapshot = .init(windows: [Self.window(10, 1, Self.expanded)])
            case "differentWindow": f.snapshot = .init(windows: [Self.window(11, 0, Self.expanded)])
            case "otherWindow": f.snapshot = .init(windows: [Self.window(10, 0, Self.expanded), Self.window(12)])
            case "noWindow": f.snapshot = .init(windows: [])
            case "timeout": f.focus = nil
            default: XCTFail()
            }
            f.advance(1)
            XCTAssertTrue(f.offers.isEmpty, scenario)
            XCTAssertTrue(f.tasks.isEmpty)
            XCTAssertLessThanOrEqual(f.reads, 5)
        }
    }

    func testChangedEvidenceBetweenSamplesOrAtOfferCannotMoveFocus() {
        for step in ["middle", "commit"] {
            for change in ["appRestart", "lostTrust", "rules", "manual", "source", "window", "host", "reactivated", "deadline"] {
                let f = Fixture()
                f.enter()
                f.fade()
                f.advance(0.135)
                let alter = { [unowned f] in
                    switch change {
                    case "appRestart": f.monitor.keepRunning(["replacement"])
                    case "lostTrust": f.monitor.cancel()
                    case "rules": f.monitor.invalidate()
                    case "manual": f.monitor.sourceChanged()
                    case "source": f.source = "Pinyin"
                    case "window": f.focus = .init(panelWindow: 7, hostWindow: 2, frame: Self.expanded, frontmost: false)
                    case "host": f.focus = .init(panelWindow: 1, hostWindow: 6, frame: Self.expanded, frontmost: false)
                    case "reactivated": f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.expanded, frontmost: true)
                    case "deadline": f.now += 1
                    default: XCTFail()
                    }
                }
                if step == "middle" { alter() } else { f.beforeAccept = alter }
                f.advance(1.1)
                XCTAssertTrue(f.offers.isEmpty, step + " " + change)
                XCTAssertTrue(f.tasks.isEmpty)
            }
        }
    }

    func testReentryAndUserChoiceCannotBeOverriddenByAnOldReturn() {
        for scenario in ["sameWindow", "replaced", "source", "edit", "timeout", "expired", "ambiguous"] {
            let f = Fixture()
            f.enter()
            f.fade()
            f.advance(0.2)
            XCTAssertEqual(f.owner(allowingWrite: true), f.host)
            switch scenario {
            case "sameWindow": f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: true)
            case "replaced": f.focus = .init(panelWindow: 4, hostWindow: 2, frame: Self.frame, frontmost: true)
            case "source": f.monitor.sourceChanged()
            case "edit": f.monitor.invalidate()
            case "timeout": f.advance(0.20)
            case "expired": f.advance(0.86)
            case "ambiguous": f.focus = nil
            default: XCTFail()
            }
            XCTAssertNotEqual(f.owner(allowingWrite: true), f.host, scenario)
            if scenario == "source" || scenario == "edit" || scenario == "timeout" {
                XCTAssertEqual(f.owner(), f.host)
            }
            if scenario == "sameWindow" || scenario == "replaced" { XCTAssertEqual(f.owner(), f.panel) }
            if case .permissionLost = f.monitor.resolve(.permissionLost) {} else { XCTFail() }
            if case .confirmed("another") = f.monitor.resolve(.confirmed("another")) {} else { XCTFail() }
        }
    }

    func testFailureBreaksTheTwoObservationSequenceAndStaleWorkIsDiscarded() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.14)
        let fade = f.snapshot
        f.snapshot = nil
        f.advance(0.06)
        f.snapshot = fade
        f.advance(0.06)
        XCTAssertTrue(f.offers.isEmpty)
        f.advance(0.11)
        XCTAssertEqual(f.offers.count, 1)

        let blocked = Fixture()
        blocked.enter()
        blocked.blocked = true
        blocked.fade()
        let oldTimer = blocked.tasks.values.first?.action
        blocked.advance(0.14)
        let completion = blocked.callback
        blocked.monitor.cancel()
        oldTimer?()
        completion?(blocked.snapshot)
        XCTAssertTrue(blocked.tasks.isEmpty)
        XCTAssertTrue(blocked.offers.isEmpty)
    }

    func testRepeatedResizeAndNotificationLossRemainBounded() {
        let f = Fixture()
        f.snapshot = nil
        f.monitor.enter(f.panel, over: f.host)
        f.advance(1.15)
        f.snapshot = .init(windows: [Self.window()])
        f.advance(0.5)
        XCTAssertEqual(f.reads, 5)
        f.fade()
        for _ in 0..<10_000 { f.monitor.resized(f.panel) }
        f.advance(2)
        XCTAssertEqual(f.peakTasks, 1)
        XCTAssertEqual(f.reads, 7)
        XCTAssertEqual(f.offers.count, 1)
        XCTAssertTrue(f.tasks.isEmpty)
    }

    func testManualChangeDuringFadeCannotBeRearmedByTheSameAnimation() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.135)
        f.source = "Pinyin"
        f.monitor.sourceChanged()
        f.monitor.resized(f.panel)
        f.advance(1)
        XCTAssertTrue(f.offers.isEmpty)
    }

    func testTemporarySourceLossAndRuleRefreshWaitForRealOwnerInsteadOfRevocation() {
        for reason in ["rules", "missing"] {
            let f = Fixture()
            f.enter()
            f.fade()
            f.advance(0.2)
            if reason == "missing" { f.source = nil }
            else { f.monitor.invalidate() }
            let held = f.monitor.resolve(.confirmed(f.panel), authorizing: true)
            guard case .pending = held else { return XCTFail("The real owner may still return: " + reason) }
            if case .confirmed(f.host) = f.monitor.resolve(.confirmed(f.host), authorizing: true) {}
            else { XCTFail() }
        }
    }

    func testNewWindowFrameOrResizeVetoesStaleProofEvenWithReusedAXHandles() {
        for change in ["atOffer", "visibleAtOffer", "beforeWrite", "resize", "visibleAgain", "unreadable"] {
            let f = Fixture()
            f.enter()
            f.fade()
            let showAgain = { [unowned f] in
                f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: false)
            }
            if change == "atOffer" { f.beforeAccept = showAgain }
            if change == "visibleAtOffer" {
                f.beforeAccept = { [unowned f] in
                    f.snapshot = .init(windows: [Self.window(10, 1, Self.expanded)])
                }
            }
            f.advance(0.2)
            if change.hasSuffix("Offer") { XCTAssertTrue(f.offers.isEmpty) }
            if change == "beforeWrite" { showAgain() }
            if change == "resize" { f.monitor.resized(f.panel) }
            if change == "visibleAgain" { f.snapshot = .init(windows: [Self.window(10, 1, Self.expanded)]) }
            if change == "unreadable" { f.snapshot = nil }
            XCTAssertNotEqual(f.owner(allowingWrite: true), f.host, change)
        }
    }

    func testOldPanelEchoCannotReactivateAfterAnObservedHostOrExpiry() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.2)
        _ = f.monitor.resolve(.confirmed(f.host))
        XCTAssertNotEqual(f.owner(), f.panel)
        f.advance(1.1)
        _ = f.monitor.resolve(.pending)
        XCTAssertNil(f.monitor.returningHost)
        XCTAssertNotEqual(f.owner(), f.panel)
        f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: true)
        XCTAssertEqual(f.owner(), f.panel)
    }

    func testMissingKeyboardAndBlockedMonitorDoNotAmplifyResizeTraffic() {
        let f = Fixture()
        f.enter()
        f.source = nil
        for _ in 0..<10_000 { f.monitor.resized(f.panel) }
        XCTAssertEqual(f.sourceReads, 1)
        XCTAssertTrue(f.tasks.isEmpty)
        XCTAssertTrue(f.offers.isEmpty)
    }

    func testDirectHandoffMustNotAuthorizeAFollowingEmptyFocusSample() {
        for previous in ["Spotlight", "regular-window-with-panel-support"] {
            var departure = PanelDeparture<String>()
            departure.confirmed(from: previous, to: "Safari", wasPanel: true,
                                usingExitEvidence: false, now: 10)
            let witness = departure.witness(for: "Safari", now: 10.1)
            XCTAssertNil(witness)
            let decision = FocusResolver.resolve(
                frontmost: "Safari", usesAccessibility: true, readApplication: { .missing },
                readElement: { .missing }, isPanel: { $0 == previous }, checkingPanel: true,
                confirmsExit: { witness == previous }
            )
            var session = FocusSession<String, Int>()
            _ = session.accept("Safari", window: nil)
            XCTAssertEqual(session.authorization(for: "Safari", decision: decision, window: nil), .pendingFocus)
        }
    }

    func testReadOnlyHostConfirmationAndElapsedAXCallRevokeTheOriginalWitness() {
        var departure = PanelDeparture<String>()
        departure.confirmed(from: "panel", to: "host", wasPanel: true, usingExitEvidence: true, now: 0)
        let old = departure.witness(for: "host", now: 0.1)
        XCTAssertEqual(old, "panel")
        guard case .confirmed("host") = departure.validate(.confirmed("host"), for: "host",
            witness: old, emptyExit: false, now: 0.2) else { return XCTFail() }
        XCTAssertNil(departure.witness(for: "host", now: 0.3))
        guard case .pending = departure.validate(.confirmed("host"), for: "host", witness: old,
            emptyExit: true, now: 0.31) else { return XCTFail("A stale read was accepted") }
        departure.confirmed(from: "panel", to: "host", wasPanel: true, usingExitEvidence: true, now: 1)
        let started = departure.witness(for: "host", now: 1.99)
        guard case .pending = departure.validate(.confirmed("host"), for: "host",
            witness: started, emptyExit: true, now: 2.01) else { return XCTFail("AX outlived the witness") }
    }

    func testOnlyUnconfirmedReturnToTheSamePanelProtectsTheNextEdge() {
        for kind in ["same", "different", "confirmed", "expired", "cancelled", "otherOwner"] {
            var departure = PanelDeparture<String>()
            departure.confirmed(from: "panel", to: "host", wasPanel: true, usingExitEvidence: true, now: 0)
            if kind == "confirmed" || kind == "cancelled" {
                let result: FocusResolver.Decision<String> = kind == "confirmed" ? .confirmed("host") : .permissionLost
                _ = departure.validate(result, for: "host", witness: "panel", emptyExit: false, now: 0.1)
            }
            if kind == "otherOwner" {
                _ = departure.validate(.confirmed("other"), for: "host", witness: "panel",
                                       emptyExit: false, now: 0.1)
            }
            let next = kind == "different" ? "other" : "panel"
            departure.confirmed(from: "host", to: next, wasPanel: false, usingExitEvidence: false,
                                now: kind == "expired" ? 1.1 : 0.2)
            XCTAssertEqual(departure.takeInterruptedHost(entering: next), kind == "same" ? "host" : nil, kind)
            XCTAssertNil(departure.takeInterruptedHost(entering: next), kind)
        }
    }

    func testEmptyPanelEvidenceIsLimitedToOneHostAndCannotOutliveItsHandoff() {
        var departure = PanelDeparture<String>()
        departure.confirmed(from: "panel", to: "Safari", wasPanel: true, usingExitEvidence: true, now: 0)
        XCTAssertEqual(departure.witness(for: "Safari", now: 0.1), "panel")
        departure.confirmed(from: "Safari", to: "Safari", wasPanel: false, usingExitEvidence: true, now: 0.2)
        XCTAssertEqual(departure.witness(for: "Safari", now: 0.3), "panel")
        departure.confirmed(from: "Safari", to: "Safari", wasPanel: false, usingExitEvidence: false, now: 0.4)
        XCTAssertNil(departure.witness(for: "Safari", now: 0.41))
        departure.confirmed(from: "panel", to: "Safari", wasPanel: true, usingExitEvidence: true, now: 2)
        XCTAssertNil(departure.witness(for: "Safari", now: 3))
        departure.confirmed(from: "panel", to: "Safari", wasPanel: true, usingExitEvidence: true, now: 4)
        XCTAssertNil(departure.witness(for: "other", now: 4.1))
        XCTAssertNil(departure.witness(for: "Safari", now: 4.2))
    }

    func testNewWorkspaceOwnerRevokesPendingOrCompletedReturn() {
        for phase in [0.15, 0.20] {
            let f = Fixture()
            f.enter()
            f.fade()
            f.advance(phase)
            f.monitor.keepHost("another")
            f.advance(2)
            XCTAssertNil(f.monitor.returningHost)
            XCTAssertEqual(f.owner(), f.panel)
            XCTAssertEqual(f.offers.count, phase < 0.2 ? 0 : 1)
        }
    }

    func testOldResizeCallbackCannotReleaseANewerVisit() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.blocked = true
        f.advance(0.14)
        let deliver = f.callback
        f.monitor.keepRunning([])
        f.monitor.enter("new", over: f.host)
        deliver?(f.snapshot)
        XCTAssertEqual(f.offers.count, 0)
        XCTAssertEqual(f.tasks.count, 1)
        f.monitor.cancel()
        XCTAssertTrue(f.tasks.isEmpty)
    }

    func testTISCanPrecedeReentryWithoutChangingHostHistory() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.20)
        f.monitor.sourceChanged()
        XCTAssertFalse(f.monitor.allowsHistory(for: f.host, actualOwner: { .confirmed(f.panel) }))
        XCTAssertFalse(f.monitor.allowsHistory(for: f.host, actualOwner: { .pending }))
        XCTAssertFalse(f.monitor.allowsHistory(for: f.host, actualOwner: { .permissionLost }))
        XCTAssertTrue(f.monitor.allowsHistory(for: f.host, actualOwner: { .confirmed(f.host) }))
    }

    func testResizeDoesNotSupersedeARealFocusConfirmation() async {
        let source = PassthroughSubject<AXNotification?, Never>()
        var check: (() -> Void)?
        var events = 0
        var followUps = 0
        let first = expectation(description: "focus event")
        let observer = FloatingApplicationObserver<String>(observe: { _, _ in source.eraseToAnyPublisher() },
            settled: { _, _ in false }, schedule: { _, work in
                check = work
                return AnyCancellable {}
            }, send: { change in
                if case .event = change { events += 1; first.fulfill() }
                if case .check = change { followUps += 1 }
            })
        defer { observer.cancel() }
        observer.update(["panel"])
        source.send(.focusedUIElementChanged)
        await fulfillment(of: [first], timeout: 1)
        let previous = check
        for _ in 0..<200 { source.send(.windowResized) }
        previous?()
        XCTAssertEqual(events, 1)
        XCTAssertEqual(followUps, 1)
    }

    func testResizeThroughPublicationGateAndNativeAuthorization() {
        for scenario in ["restore", "delayedPage", "ruleEdit", "reopened", "manual", "missingSource"] {
            verifyPipeline(scenario)
        }
    }

    private func verifyPipeline(_ scenario: String) {
        typealias Core = SourceReconciliationCore
        typealias Action = Core.Action<String, String>
        let f = Fixture()
        f.enter()
        var session = FocusSession<String, Int>()
        _ = session.accept(f.panel, window: 1)
        var owner: FocusResolver.Decision<String> = .confirmed(f.panel)
        var actual = "US"
        var target = scenario == "ruleEdit" ? "US" : "Pinyin"
        var history = "Pinyin"
        var selected: [String] = []
        var waiting = ["delayedPage", "reopened", "manual"].contains(scenario)
        var deferred: (() -> Void)?
        let relay = Core.SerializedActionRelay<Action>(onFault: { XCTFail("\($0)") })
        let gate = Core.AutomaticContextGate<Action>(
            now: { f.now }, schedule: { _, work in deferred = work; return AnyCancellable {} },
            awaitingPage: { waiting }, apply: { relay.send($0) }
        )
        let states = Core.states(
            actions: relay.publisher,
            initial: Core.Snapshot(appKind: f.panel, inputSource: "US", inputSourceChangeReason: false),
            dependencies: {
                .init(readActual: { actual }, rule: { _ in (target, true) }, select: { value, _, _, authorize in
                    InputSourceSwitcher.selectResolvedInputSource(resolve: { value },
                        authorizeSelection: authorize, onSelectionAttempt: gate.recordSelectionAttempt,
                        select: { selected.append($0); actual = $0; f.source = actual; return .accepted })
                }, cache: { app, value in
                    if app == f.host, f.monitor.allowsHistory(for: app, actualOwner: { owner }) { history = value }
                }, noChanges: false, system: false, gate: gate,
                didObserveExternalChange: { _, _ in f.monitor.sourceChanged() }, now: { f.now },
                selectionFocus: { app in
                    let decision = f.monitor.resolve(owner, authorizing: true)
                    return session.authorization(for: app, decision: decision, window: nil)
                })
            }, sameContext: ==
        ).sink { _ in }
        let observations = PassthroughSubject<String?, Never>()
        let forced = PassthroughSubject<String?, Never>()
        let publication = ApplicationObservation.contexts(
            observations: observations.eraseToAnyPublisher(), forcedRefreshes: forced.eraseToAnyPublisher(), sameContext: ==
        ).sink { value in
            guard let value else { return }
            _ = session.accept(value, window: nil)
            gate.submit(.appChanged(value))
        }
        let events = PassthroughSubject<AXNotification?, Never>()
        let subscription = ApplicationObservation.floatingWindowChanges(
            applications: Just([f.panel]).eraseToAnyPublisher(), bundleIdentifier: { $0 },
            resized: { f.monitor.resized($0) }, observe: { _, _ in events.eraseToAnyPublisher() }
        ).sink { _ in }
        defer {
            f.onAccept = { _ in }
            subscription.cancel()
            publication.cancel()
            states.cancel()
            gate.cancel()
        }
        f.onAccept = { [unowned f] app in
            if scenario == "missingSource" { f.source = nil }
            observations.send(app)
        }
        f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.expanded, frontmost: false)
        f.snapshot = .init(windows: [Self.window(10, 0, Self.expanded)])
        events.send(.windowResized)
        f.advance(0.2)
        XCTAssertEqual(session.owner, f.host)
        if scenario == "ruleEdit" {
            target = "Pinyin"
            f.monitor.invalidate()
            gate.invalidate()
            forced.send(f.host)
        }
        if scenario == "manual" {
            actual = "Pinyin"
            f.source = actual
            relay.send(.inputSourceChanged(actual))
        }
        if scenario == "reopened" {
            f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: true)
            events.send(.windowResized)
        }
        if scenario == "delayedPage" { f.advance(0.25) }
        waiting = false
        gate.pageVerified()
        if ["missingSource", "ruleEdit", "delayedPage"].contains(scenario) {
            XCTAssertTrue(selected.isEmpty, scenario)
            XCTAssertTrue(gate.hasPendingContext, scenario)
            f.source = actual
            owner = .confirmed(f.host)
            deferred?()
        }
        if scenario == "restore" {
            actual = "US"
            f.source = actual
            relay.send(.inputSourceChanged(actual))
        }
        XCTAssertEqual(history, "Pinyin", scenario)
        XCTAssertEqual(selected, ["manual", "reopened"].contains(scenario) ? [] : ["Pinyin"], scenario)
        XCTAssertFalse(gate.hasPendingContext, scenario)
    }

    func testReadOnlyVerificationOfReentryDoesNotReleaseThePreviousHostsHistory() {
        for browser in [true, false] {
            let f = Fixture()
            f.enter()
            f.fade()
            f.advance(0.2)
            f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: true)
            XCTAssertEqual(f.owner(allowingWrite: !browser), f.panel)
            XCTAssertFalse(f.monitor.allowsHistory(for: f.host, actualOwner: { .confirmed(f.panel) }))
        }
    }

    func testAfterSettlementANewVisiblePanelCanTakeFocusEvenWhenItsAppIsNotFrontmost() {
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.2)
        _ = f.monitor.resolve(.confirmed(f.host))
        f.advance(1.1)
        XCTAssertNotEqual(f.owner(), f.panel)
        f.focus = .init(panelWindow: 3, hostWindow: 2, frame: Self.frame, frontmost: false)
        f.snapshot = .init(windows: [Self.window(12)])
        XCTAssertEqual(f.owner(), f.panel)
    }

    func testSiblingAppearingAfterFadeBlocksTheReturnAndTheLastWrite() {
        for moment in ["offer", "select"] {
            let f = Fixture()
            f.enter()
            f.fade()
            let addWindow = { [unowned f] in
                f.snapshot = .init(windows: [Self.window(10, 0, Self.expanded), Self.window(22)])
            }
            if moment == "offer" { f.beforeAccept = addWindow }
            f.advance(0.2)
            if moment == "select" { addWindow() }
            XCTAssertNotEqual(f.owner(allowingWrite: true), f.host)
        }
    }

    func testSettledEchoGuardFallsBackToNormalAXWhenOldHiddenWindowIsNotVerified() {
        for evidence: Snapshot? in [nil, .init(windows: [Self.window(12, 0.7)]),
                                    .init(windows: [Self.window(12), Self.window(13)])] {
            let f = Fixture()
            f.enter()
            f.fade()
            f.advance(0.20)
            _ = f.monitor.resolve(.confirmed(f.host))
            f.advance(1.1)
            f.focus = .init(panelWindow: 3, hostWindow: 2, frame: Self.frame, frontmost: false)
            f.snapshot = evidence
            XCTAssertEqual(f.owner(), f.panel)
            f.advance(5)
            XCTAssertEqual(f.owner(), f.panel)
        }
    }

    func testContextSelectionProtectsOnlyTheInterruptedEdge() {
        typealias Core = SourceReconciliationCore
        typealias Action = Core.Action<AppKind, String>
        let actions = Core.SerializedActionRelay<Action>(onFault: { XCTFail("\($0)") })
        var protection: [Bool] = []
        let gate = Core.AutomaticContextGate<Action>(
            now: { 0 }, schedule: { _, _ in XCTFail("Unexpected timer"); return AnyCancellable {} },
            apply: { action in
                if case let .appChanged(_, protect) = action { protection.append(protect) }
            })
        let contexts = ContextSelection(gate: gate, actions: actions)
        let host = NSRunningApplication.current
        contexts.receive(.normal(app: host), focusRevision: 0)
        contexts.receive(.normal(app: host), focusRevision: 0, interruptedHost: host)
        contexts.receive(.normal(app: host), focusRevision: 0)
        contexts.receive(nil, focusRevision: 0)
        contexts.receive(.normal(app: host), focusRevision: 0, interruptedHost: host)
        XCTAssertEqual(protection, [false, true, false, false])
    }

    func testReentryBeforeTISDoesNotDonateAnUnreportedChoiceToUnconfirmedHost() {
        typealias Core = SourceReconciliationCore
        let f = Fixture()
        f.enter()
        f.fade()
        f.advance(0.20)
        var session = FocusSession<String, Int>()
        _ = session.accept(f.host, window: nil)
        var departure = PanelDeparture<String>()
        departure.confirmed(from: f.panel, to: f.host, wasPanel: true, usingExitEvidence: true, now: f.now)
        f.advance(0.15)
        f.focus = .init(panelWindow: 1, hostWindow: 2, frame: Self.frame, frontmost: true)
        guard let incoming = f.owner() else { return XCTFail("Should recognize reentry") }
        XCTAssertEqual(incoming, f.panel)
        let previous = session.owner
        departure.confirmed(from: previous, to: incoming, wasPanel: false, usingExitEvidence: false, now: f.now)
        _ = session.accept(incoming, window: 1)
        f.monitor.cancel()
        f.monitor.enter(incoming, over: f.host)
        var history = "Pinyin"
        let deps = Core.Dependencies<String, String, Bool>(
            readActual: { "US" }, rule: { _ in ("Pinyin", true) },
            select: { _, _, _, _ in XCTFail("Do not override the unreported choice"); return .revoked },
            cache: { app, value in
                if app == f.host, f.monitor.allowsHistory(for: app, actualOwner: { .confirmed(f.panel) }) {
                    history = value
                }
            }, noChanges: false, system: false
        )
        let initial = Core.Snapshot(appKind: f.host, inputSource: "Pinyin", inputSourceChangeReason: false)
        let interrupted = departure.takeInterruptedHost(entering: incoming)
        XCTAssertEqual(interrupted, previous)
        XCTAssertNil(departure.takeInterruptedHost(entering: incoming))
        let after = Core.reduce(initial, .appChanged(incoming, protectHandoff: interrupted == previous),
                                deps: deps, sameContext: ==)
        XCTAssertEqual(after.appKind, f.panel)
        XCTAssertEqual(after.actualSource, "US")
        XCTAssertEqual(history, "Pinyin")
    }
}
