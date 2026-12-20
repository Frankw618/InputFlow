import AppKit
import AXSwift
import Combine
import XCTest
import WindowFocusKit
@testable import Input_Source_Pro

@MainActor
final class FocusRecoveryTests: XCTestCase {
    private typealias Observer = FloatingApplicationObserver<String>

    func testTwoMissingSystemAttributesNeedWindowEvidenceOnActivationAndBeforeWriting() {
        var session = FocusSession<String, Int>()
        _ = session.accept("editor", window: nil)
        func decision(hasWindow: Bool) -> FocusResolver.Decision<String> {
            FocusResolver.resolve(frontmost: "messenger", usesAccessibility: true,
                readApplication: { .missing }, readElement: { .missing }, isPanel: { _ in false },
                checkingPanel: true, confirmsOrdinaryWindow: { $0 == "messenger" && hasWindow })
        }
        // The old pending-owner fallback could publish an app but never authorize its source.
        XCTAssertEqual(session.pendingOwner(frontmost: "messenger", checkingPanel: false, refreshingRules: false,
                                            step: 3, isPanel: false, exited: false), "messenger")
        XCTAssertEqual(session.authorization(for: "messenger", decision: decision(hasWindow: false),
                                             window: nil), .pendingFocus)
        guard case .confirmed(let owner) = decision(hasWindow: true) else { return XCTFail("Missing window proof") }
        _ = session.accept(owner, window: 40)
        XCTAssertEqual(session.authorization(for: "messenger", decision: decision(hasWindow: true), window: 40), .allowed)
        XCTAssertEqual(session.authorization(for: "messenger", decision: decision(hasWindow: true), window: 41), .revoked)
        XCTAssertEqual(session.authorization(for: "messenger", decision: decision(hasWindow: false),
                                             window: nil), .pendingFocus)
    }

    func testOrdinaryWindowCannotResolveAnAXFailureOrPanelConflict() {
        typealias Read = FocusResolver.Reading<String>
        for pair: (Read, Read) in [(.denied, .missing), (.missing, .denied), (.unreachable, .missing),
                                   (.missing, .unreachable), (.missing, .focused("remote")),
                                   (.focused("old"), .missing), (.focused("host"), .focused("panel"))] {
            let answer = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
                readApplication: { pair.0 }, readElement: { pair.1 }, isPanel: { $0 == "panel" },
                checkingPanel: true, confirmsOrdinaryWindow: { _ in XCTFail("A failure is not noValue"); return true })
            if case .confirmed = answer { XCTFail("Conflicting focus must block the host") }
        }
        let panel = FocusResolver.resolve(frontmost: "panel", usesAccessibility: true,
            readApplication: { .missing }, readElement: { .missing }, isPanel: { $0 == "panel" },
            checkingPanel: true, confirmsOrdinaryWindow: { _ in XCTFail("Unexpected panel fallback"); return true })
        guard case .pending = panel else { return XCTFail() }
        let exit = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
            readApplication: { .missing }, readElement: { .missing }, isPanel: { _ in false },
            checkingPanel: true, confirmsExit: { true },
            confirmsOrdinaryWindow: { _ in XCTFail("Existing panel proof takes precedence"); return false })
        guard case .confirmed("host") = exit else { return XCTFail() }
    }

    func testNoValueRecoveryIsLimitedToOrdinaryApplications() {
        for id: String? in [nil, "", "com.apple.campo", "com.apple.Spotlight", "com.eusoft.eudic",
                            "com.hezongyidev.Bob", "com.apple.Safari", "com.google.Chrome"] {
            XCTAssertFalse(OrdinaryWindowFocus.eligible(bundleID: id, regular: true, previousWasPanel: false))
        }
        for id in ["test.chat", "test.desktop"] {
            XCTAssertTrue(OrdinaryWindowFocus.eligible(bundleID: id, regular: true, previousWasPanel: false))
            XCTAssertFalse(OrdinaryWindowFocus.eligible(bundleID: id, regular: false, previousWasPanel: false))
            XCTAssertFalse(OrdinaryWindowFocus.eligible(bundleID: id, regular: true, previousWasPanel: true))
        }
    }

    func testOrdinaryWindowRequiresAStableVisibleKeyWindowAndStillEmptySystemFocus() {
        func proof(_ failure: String) -> Int? {
            var reads = 0, matches = 0, fronts = 0
            var current = true
            let app = WindowApplicationFocus<Int>(
                frontmost: {
                    fronts += 1
                    return .value(failure != "background" && !(failure == "lateBackground" && fronts == 2))
                },
                focusedElement: {
                    if failure == "field" { return .value(99) }
                    if failure == "timeout" { return .unavailable(.timedOut) }
                    return .unavailable(.noValue)
                },
                focusedWindow: {
                    reads += 1
                    if failure == "noKey" { return .unavailable(.noValue) }
                    return .value(failure == "different" || failure == "replacement" && reads == 2 ? 9 : 7)
                },
                role: { _ in .value(failure == "sheet" ? "AXSheet" : "AXWindow") },
                subrole: { _ in .value(failure == "floating" ? "AXFloatingWindow" : "AXStandardWindow") },
                modal: { _ in .value(failure == "modal") },
                minimized: { _ in .value(failure == "minimized") }
            )
            return OrdinaryWindowFocus.confirm(
                application: app, mainWindow: { failure == "noMain" ? nil : 7 },
                visibleIdentity: { element in
                    XCTAssertEqual(element, 7)
                    matches += 1
                    if failure == "offscreen" { return nil }
                    let id: CGWindowID = failure == "changedNumber" && matches > 1 ? 31 : 30
                    return WindowIdentity(id: id, pid: 7)
                },
                stillMissing: {
                    if failure == "ended" { current = false }
                    return failure != "systemRecovered"
                },
                isCurrent: { current }
            )
        }
        XCTAssertEqual(proof("ok"), 7)
        for cause in ["noMain", "noKey", "background", "lateBackground", "field", "timeout", "different",
                      "replacement", "sheet", "floating", "modal", "minimized", "offscreen", "changedNumber",
                      "systemRecovered", "ended"] {
            XCTAssertNil(proof(cause), cause)
        }
    }

    func testOrdinaryWindowNeedsUniqueGeometryTheFrontLayerAndNoPanel() {
        let frame = CGRect(x: -142, y: 50, width: 540, height: 650)
        func row(_ id: Int, pid: pid_t = 8, layer: Int = 0, alpha: Double = 1,
                 visible: Bool = true) -> [String: Any] {
            [kCGWindowNumber as String: CGWindowID(id), kCGWindowOwnerPID as String: pid,
             kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowIsOnscreen as String: visible, kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        func identify(_ rows: [[String: Any]]) -> WindowIdentity? {
            OrdinaryWindowFocus.frontWindow(pid: 8, frame: frame, panelPIDs: [44], entries: rows)
        }
        XCTAssertEqual(identify([row(9, pid: 19, layer: 30), row(1), row(2, pid: 22)]), .init(id: 1, pid: 8))
        XCTAssertNil(identify([row(1), row(2)]))
        XCTAssertNil(identify([row(1), row(1)]))
        XCTAssertNil(identify([row(1, visible: false)]))
        XCTAssertNil(identify([row(1, alpha: 0.1)]))
        XCTAssertNil(identify([row(1, layer: 5)]))
        XCTAssertNil(identify([row(9, pid: 19), row(1)]))
        XCTAssertNil(identify([row(1), row(9, pid: 44, layer: 30)]))
        for level in [NSWindow.Level.floating, .modalPanel, .popUpMenu] {
            XCTAssertNil(identify([row(5, pid: 19, layer: level.rawValue), row(1)]))
        }
        XCTAssertNil(identify([row(1), [:]]))
        XCTAssertNil(identify([]))
    }

    func testOrdinaryWindowMustStillAuthorizeTheConfiguredSourceAtTheWriteBoundary() {
        typealias Core = SourceReconciliationCore
        for fault in ["none", "missing", "timeout", "newPanel", "newWindow", "inputChanged", "late"] {
            var session = FocusSession<String, Int>()
            _ = session.accept("editor", window: nil)
            var checks = 0
            func focus(_ writing: Bool) -> FocusResolver.Decision<String> {
                FocusResolver.resolve(
                    frontmost: "chat", usesAccessibility: true,
                    readApplication: { writing && fault == "timeout" ? .unreachable : .missing },
                    readElement: { writing && fault == "newPanel" ? .focused("panel") : .missing },
                    isPanel: { $0 == "panel" }, checkingPanel: writing,
                    confirmsOrdinaryWindow: { app in
                        checks += 1
                        return app == "chat" && !(writing && fault == "missing")
                    })
            }
            guard case .confirmed(let incoming) = focus(false) else { return XCTFail("Activation was not resolved") }
            XCTAssertTrue(session.accept(incoming, window: 8))
            var actual = "US"
            var writes: [String] = []
            var now: TimeInterval = 0
            let deps = Core.Dependencies<String, String, Bool>(
                readActual: { actual },
                rule: { $0 == "chat" ? ("Pinyin", true) : nil },
                select: { source, _, _, authorize in
                    InputSourceSwitcher.selectResolvedInputSource(resolve: {
                        if fault == "inputChanged" { actual = "user" }
                        if fault == "late" { now = 1.1 }
                        return source
                    }, authorizeSelection: authorize, select: {
                        writes.append($0)
                        actual = $0
                        return .accepted
                    })
                },
                noChanges: false, system: false, now: { now },
                selectionFocus: { owner in
                    session.authorization(for: owner, decision: focus(true), window: fault == "newWindow" ? 9 : 8)
                })
            let initial = Core.Snapshot(appKind: "editor", inputSource: "US", inputSourceChangeReason: false)
            let result = Core.reduce(initial, .appChanged("chat"), deps: deps, sameContext: ==)
            XCTAssertEqual(result.appKind, "chat")
            XCTAssertEqual(actual, fault == "none" ? "Pinyin" : fault == "inputChanged" ? "user" : "US", fault)
            XCTAssertEqual(writes, fault == "none" ? ["Pinyin"] : [], fault)
            XCTAssertEqual(checks, ["timeout", "newPanel", "late"].contains(fault) ? 1 : 2, fault)
        }
    }

    func testOrdinaryWindowProofNeverRunsForANormalPositiveReadOrUnknownForeground() {
        for checking in [false, true] {
            let result = FocusResolver.resolve(frontmost: "editor", usesAccessibility: true,
                readApplication: { .focused("editor") }, readElement: { .focused("editor") },
                isPanel: { _ in false }, checkingPanel: checking,
                confirmsOrdinaryWindow: { _ in XCTFail("No extra AX work for positive focus"); return true })
            guard case .confirmed("editor") = result else { return XCTFail() }
        }
        let unknown = FocusResolver.resolve(frontmost: nil as String?, usesAccessibility: true,
            readApplication: { .missing }, readElement: { .missing }, isPanel: { _ in false }, checkingPanel: true,
            confirmsOrdinaryWindow: { _ in XCTFail("No foreground owner"); return true })
        guard case .pending = unknown else { return XCTFail() }
    }

    func testRuleRefreshCanClearPublicationWithoutForgettingThePanel() {
        for conflict in [false, true] {
            var session = FocusSession<String, Int>()
            _ = session.accept("panel", window: 1)
            for step in 0...5 {
                let checking = session.owner == "panel"
                let decision = FocusResolver.resolve(
                    frontmost: "host", usesAccessibility: true,
                    readApplication: { conflict && step > 0 ? .focused("host") : .unreachable },
                    readElement: { conflict && step > 0 ? .focused("panel") : .unreachable },
                    isPanel: { $0 == "panel" }, checkingPanel: checking
                )
                guard case .pending = decision else { return XCTFail("Invented a panel exit") }
                XCTAssertNil(session.pendingOwner(frontmost: "host", checkingPanel: checking, refreshingRules: step == 0,
                                                  step: step, isPanel: checking, exited: false))
                XCTAssertEqual(session.owner, "panel")
                XCTAssertEqual(session.authorization(for: "panel", decision: .confirmed("panel"), window: 1), .revoked)
            }
            XCTAssertFalse(session.accept("panel", window: 1))
            XCTAssertEqual(session.authorization(for: "panel", decision: .confirmed("panel"), window: 1), .allowed)
            XCTAssertTrue(session.accept("host", window: nil))
        }
    }

    func testExitedOwnerAndOrdinaryWorkspaceHandoffsCanRecoverAfterRuleGap() {
        var session = FocusSession<String, Int>()
        _ = session.accept("panel", window: 1)
        XCTAssertNil(session.pendingOwner(frontmost: "host", checkingPanel: true, refreshingRules: true,
                                           step: 0, isPanel: true, exited: false))
        XCTAssertNil(session.pendingOwner(frontmost: "host", checkingPanel: true, refreshingRules: false,
                                           step: 1, isPanel: true, exited: true))
        XCTAssertNil(session.owner)
        XCTAssertEqual(session.pendingOwner(frontmost: "host", checkingPanel: false, refreshingRules: false,
                                             step: 2, isPanel: false, exited: false), "host")
        XCTAssertEqual(session.pendingOwner(frontmost: "other", checkingPanel: false, refreshingRules: false,
                                             step: 1, isPanel: false, exited: false), "host")
        XCTAssertEqual(session.pendingOwner(frontmost: "other", checkingPanel: false, refreshingRules: false,
                                             step: 3, isPanel: false, exited: false), "other")
    }

    func testAmbiguousAXReadsNeverSelectTheHostOverVerifiedPanel() {
        for application: FocusResolver.Reading<String> in [.unreachable, .missing] {
            let unknown = FocusResolver.resolve(
                frontmost: "host", usesAccessibility: true, readApplication: { application },
                readElement: { .missing }, isPanel: { $0 == "panel" }, checkingPanel: true
            )
            guard case .pending = unknown else { return XCTFail() }
            let resolved = FocusResolver.resolve(
                frontmost: "host", usesAccessibility: true, readApplication: { application },
                readElement: { .focused("panel") }, isPanel: { $0 == "panel" }, checkingPanel: true
            )
            guard case .confirmed("panel") = resolved else { return XCTFail() }
        }
        let denied = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
            readApplication: { .denied }, readElement: { XCTFail(); return .missing },
            isPanel: { _ in false }, checkingPanel: true)
        guard case .permissionLost = denied else { return XCTFail() }
        let conflict = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
            readApplication: { .focused("host") }, readElement: { .focused("panel") },
            isPanel: { $0 == "panel" }, checkingPanel: true)
        guard case .pending = conflict else { return XCTFail() }
    }

    func testOrdinaryFocusConflictWithFrontmostElementCannotAuthorizeOldOwner() {
        var session = FocusSession<String, Int>()
        _ = session.accept("previous", window: nil)
        for panelCheck in [true, false] {
            let result = FocusResolver.resolve(frontmost: "incoming", usesAccessibility: true,
                readApplication: { .focused("previous") }, readElement: { .focused("incoming") },
                isPanel: { _ in false }, checkingPanel: panelCheck)
            XCTAssertEqual(session.authorization(for: "previous", decision: result, window: nil), .pendingFocus)
        }
        let remote = FocusResolver.resolve(frontmost: "previous", usesAccessibility: true,
            readApplication: { .focused("previous") }, readElement: { .focused("helper") },
            isPanel: { _ in false }, checkingPanel: true)
        XCTAssertEqual(session.authorization(for: "previous", decision: remote, window: nil), .allowed)
    }

    func testTwoStaleAXAnswersCannotAuthorizeTheOldOrdinaryApp() {
        var session = FocusSession<String, Int>()
        _ = session.accept("A", window: nil)
        for checking in [true, false] {
            for element: FocusResolver.Reading<String> in [.focused("A"), .missing, .focused("helper")] {
                let decision = FocusResolver.resolve(
                    frontmost: "B", usesAccessibility: true, readApplication: { .focused("A") },
                    readElement: { element }, isPanel: { _ in false }, checkingPanel: checking
                )
                XCTAssertEqual(session.authorization(for: "A", decision: decision, window: nil), .pendingFocus)
            }
        }
    }

    func testActivationCanPrecedeWorkspaceAndAXCanOutliveIt() {
        XCTAssertTrue(FocusResolver.needsActivationCheck(announced: "B", previous: "A", current: "A"))
        XCTAssertTrue(FocusResolver.needsActivationCheck(announced: "B", previous: "A", current: nil))
        XCTAssertFalse(FocusResolver.needsActivationCheck(announced: "B", previous: "A", current: "B"))
        XCTAssertFalse(FocusResolver.needsActivationCheck(announced: "B", previous: "A", current: "C"))
        XCTAssertFalse(FocusResolver.needsActivationCheck(announced: nil, previous: "A", current: "A"))
        guard case .pending = FocusResolver.revalidated(.confirmed("A"), initial: "A", current: "B"),
              case .permissionLost = FocusResolver.revalidated(.permissionLost, initial: "A", current: "B"),
              case .confirmed("panel") = FocusResolver.revalidated(.confirmed("panel"), initial: "A", current: "A")
        else { return XCTFail("An AX read is valid only across a stable workspace") }
    }

    func testEmptyPanelAndFocusedHostRecoverPersistentNoValueAfterMenuDismissal() {
        var session = FocusSession<String, Int>()
        _ = session.accept("panel", window: 1)
        for cleared in [false, true] {
            let decision = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
                readApplication: { .missing }, readElement: { .missing },
                isPanel: { $0 == "panel" }, checkingPanel: true, confirmsExit: { cleared })
            if cleared {
                guard case .confirmed("host") = decision else { return XCTFail("Closed panel stayed active") }
                XCTAssertTrue(session.accept("host", window: nil))
            } else {
                guard case .pending = decision else { return XCTFail("Missing reads cannot imply departure") }
                XCTAssertFalse(session.accept("panel", window: 1))
            }
        }
        let timeout = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
            readApplication: { .missing }, readElement: { .unreachable }, isPanel: { _ in false },
            checkingPanel: true, confirmsExit: { XCTFail("A timeout is not a verified exit"); return true })
        guard case .pending = timeout else { return XCTFail() }
    }

    func testHandoffWhileOtherPanelsAppearExitOrReorder() async {
        for delay in [30, 140, 300, 500] {
            let changes = PassthroughSubject<AXNotification?, Never>()
            var firstChecks = 0
            var subscriptions = 0
            var cancellations = 0
            var time = 0
            var next: (delay: Int, action: () -> Void)?
            let runtime = Runtime()
            let began = expectation(description: "first AX handoff sample")
            let observer = Observer(observe: { app, _ in
                guard app == "panel" else { return Empty().eraseToAnyPublisher() }
                subscriptions += 1
                return changes.handleEvents(receiveCancel: { cancellations += 1 }).eraseToAnyPublisher()
            }, settled: { _, _ in runtime.session.owner == "panel" }, schedule: { delay, work in
                next = (Int((delay * 1_000).rounded()), work)
                return AnyCancellable {}
            }, send: { change in
                if case .event = change { firstChecks += 1; began.fulfill() }
                runtime.window = time >= delay ? 1 : nil
                runtime.ax.send(())
            })
            observer.update(["panel"])
            changes.send(.windowCreated)
            await fulfillment(of: [began], timeout: 1)
            observer.update(["panel", "other"])
            observer.update(["other", "panel"])
            observer.update(["panel"])
            XCTAssertEqual(subscriptions, 1)
            XCTAssertEqual(cancellations, 0)
            XCTAssertEqual(firstChecks, 1)
            var times: [Int] = []
            while let pending = next {
                next = nil
                time += pending.delay
                times.append(time)
                pending.action()
            }
            XCTAssertEqual(times, delay < 80 ? [80] : delay < 200 ? [80, 200] : [80, 200, 400])
            if delay > 400 {
                let heartbeat = expectation(description: "independent confirmation")
                XCTAssertEqual(runtime.contexts, ["host"])
                runtime.window = 1
                runtime.delivered = { heartbeat.fulfill() }
                runtime.triggers.send(.heartbeat)
                await fulfillment(of: [heartbeat], timeout: 1)
            }
            XCTAssertEqual(runtime.contexts, ["host", "panel"])
            XCTAssertEqual(runtime.writes, ["US"])
            observer.cancel()
            XCTAssertEqual(cancellations, 1)
        }
    }

    func testSilentObserverIsReplacedOnlyAfterIndependentConfirmation() {
        var health = PanelHealth<String>()
        var subscriptions: [String] = []
        var cancelled: [String] = []
        let observer = Observer(observe: { app, _ in
            subscriptions.append(app)
            return Empty(completeImmediately: false)
                .handleEvents(receiveCancel: { cancelled.append(app) }).eraseToAnyPublisher()
        }, settled: { _, _ in false }, send: { _ in })
        observer.update(["panel", "other"])
        var owner = "host"
        var time: TimeInterval = 0
        func independent(_ next: String) {
            if let stale = health.independent(previous: owner, current: next, now: time, isPanel: { $0 == "panel" }) {
                observer.repair(stale)
            }
            owner = next
        }
        independent("panel")
        XCTAssertTrue(cancelled.isEmpty)
        for index in 1...99 {
            time = Double(index) / 100
            independent("panel")
        }
        XCTAssertTrue(cancelled.isEmpty, "A duplicate TIS burst must not churn a healthy observer")
        time = 1
        independent("panel")
        XCTAssertEqual(cancelled, ["panel"])
        independent("host")
        health.receivedEvent(from: "panel")
        independent("host")
        for _ in 0..<21_600 { time += 1; independent("host") }
        XCTAssertEqual(subscriptions, ["panel", "other", "panel"])
        observer.cancel()
        XCTAssertEqual(cancelled.sorted(), subscriptions.sorted())
    }

    func testNoCallbackOrChangedSourceRequiredAndManualChoiceSurvives() async {
        let runtime = Runtime()
        runtime.window = 1
        let signal = expectation(description: "TIS, even if source ID is unchanged")
        runtime.delivered = { signal.fulfill() }
        runtime.triggers.send(.notification)
        await fulfillment(of: [signal], timeout: 1)
        runtime.delivered = nil
        XCTAssertEqual(runtime.actual, "US")
        runtime.manual("Pinyin")
        runtime.transportError = true
        runtime.ax.send(())
        runtime.transportError = false
        for _ in 0..<1_000 { runtime.ax.send(()) }
        XCTAssertEqual(runtime.actual, "Pinyin")
        XCTAssertEqual(runtime.writes, ["US"])
        runtime.window = 2
        runtime.ax.send(())
        XCTAssertEqual(runtime.actual, "US")
        runtime.manual("Pinyin")
        runtime.window = nil
        runtime.ax.send(())
        runtime.window = 2
        runtime.ax.send(())
        XCTAssertEqual(runtime.writes, ["US", "US", "US"])
    }

    func testTrustAndSessionTransitionsDetachAndReseedProductionObservation() {
        let runtime = Runtime()
        runtime.configuration.send(.paused)
        runtime.window = 1
        runtime.triggers.send(.notification)
        runtime.ax.send(())
        XCTAssertEqual(runtime.contexts.last, "none")
        XCTAssertTrue(runtime.writes.isEmpty)
        runtime.configuration.send(.ordinary)
        XCTAssertEqual(runtime.contexts.last, "host")
        runtime.configuration.send(.active)
        XCTAssertEqual(runtime.writes, ["US"])
        runtime.window = nil
        runtime.configuration.send(.paused)
        runtime.configuration.send(.active)
        XCTAssertEqual(runtime.contexts.last, "host")
    }

    /// Only the system inputs and TIS writer are simulated. Combine activation,
    /// AX resolution, session edges, deduplication and reduction use app code.
    @MainActor
    private final class Runtime {
        enum Mode { case active, ordinary, paused }
        let configuration = CurrentValueSubject<Mode, Never>(.active)
        let triggers = PassthroughSubject<InputSourceVM.Trigger, Never>()
        let ax = PassthroughSubject<Void, Never>()
        let explicit = PassthroughSubject<String?, Never>()
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("\($0)") }
        )
        var session = FocusSession<String, Int>()
        var window: Int?
        var transportError = false
        var actual = "Pinyin"
        var contexts: [String] = []
        var writes: [String] = []
        var delivered: (() -> Void)?
        var tokens = Set<AnyCancellable>()

        init() {
            SourceReconciliationCore.states(
                actions: actions.publisher,
                initial: .init(appKind: nil, inputSource: actual, inputSourceChangeReason: false),
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return .init(
                        readActual: { self.actual },
                        rule: { $0 == "panel" ? ("US", true) : nil },
                        select: { target, _, _, _ in
                            self.writes.append(target)
                            self.actual = target
                            return .accepted
                        },
                        noChanges: false, system: false
                    )
                }, sameContext: ==
            ).sink { _ in }.store(in: &tokens)

            let inputs = ApplicationObservation.independentChanges(
                triggers: triggers.eraseToAnyPublisher(), enabled: Just(true).eraseToAnyPublisher()
            ).map { _ in () }
            let observations = ApplicationObservation.updates(
                configurations: configuration.eraseToAnyPublisher(),
                events: { [ax] mode -> AnyPublisher<Void, Never> in
                    guard mode == .active else { return Empty().eraseToAnyPublisher() }
                    return ax.merge(with: inputs).eraseToAnyPublisher()
                },
                currentApplication: { [weak self] mode, _ -> String? in
                    guard let self, mode != .paused else { return nil }
                    let owner = self.window == nil ? "host" : "panel"
                    let result = FocusResolver.resolve(
                        frontmost: "host", usesAccessibility: mode == .active,
                        readApplication: { .focused(self.transportError ? "host" : owner) },
                        readElement: { self.transportError ? .unreachable : .focused(owner) },
                        isPanel: { $0 == "panel" }, checkingPanel: true
                    )
                    guard case let .confirmed(app) = result else { return self.session.owner }
                    let previous = self.session.owner
                    if self.session.accept(app, window: app == "panel" ? self.window : nil), previous == app {
                        self.explicit.send(app)
                    }
                    return app
                },
                refreshExisting: { _ in },
                observe: { app, _ in Just(app).eraseToAnyPublisher() }
            )
            ApplicationObservation.contexts(
                observations: observations, forcedRefreshes: explicit.eraseToAnyPublisher(), sameContext: ==
            ).sink { [weak self] context in
                guard let self else { return }
                self.contexts.append(context ?? "none")
                self.actions.send(context.map { .appChanged($0) } ?? .contextObserved(nil))
                self.delivered?()
            }.store(in: &tokens)
        }

        func manual(_ source: String) {
            actual = source
            actions.send(.inputSourceChanged(source))
        }
    }

    private final class PageResults: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [BrowserObservation.Snapshot]
        private var reads = 0
        var count: Int { lock.withLock { reads } }

        init(_ values: [BrowserObservation.Snapshot]) { self.values = values }

        func next() -> BrowserObservation.Snapshot {
            lock.withLock {
                reads += 1
                return values.isEmpty ? .unknown : values.removeFirst()
            }
        }
    }

    private typealias BrowserEvent = NSRunningApplication.WatchAXOutput
    private typealias Page = BrowserObservation.Snapshot

    private func pagePublisher(_ browser: BrowserObservation, _ events: PassthroughSubject<BrowserEvent, Never>,
                               eligible: @escaping () -> Bool = { true },
                               verify: @escaping () -> SelectionAuthorization = { .allowed },
                               hasAddressDefault: @escaping () -> Bool = { true })
        -> AnyPublisher<Page, Never> {
        let app = NSRunningApplication.current
        return browser.pages(for: .init(pid: app.processIdentifier, browser: .safari),
                             events: events.eraseToAnyPublisher(), retaining: app,
                             eligible: eligible, verifyOwner: verify, hasAddressDefault: hasAddressDefault,
                             lookup: { _ in .noMatch })
            .compactMap { context in
                context.getBrowserInfo().map {
                    Page(url: $0.url, addressBar: $0.isFocusedOnAddressBar,
                         hasKnownField: $0.isFocusedOnAddressBar || browser.confirmedPageFocus)
                }
            }
            .eraseToAnyPublisher()
    }

    func testUnreadableAddressFieldDoesNotUseAStalePage() {
        for failure in [AXError.cannotComplete, .invalidUIElement, .apiDisabled] {
            let page = Page.capture(addressBar: { throw failure }, page: {
                XCTFail("An unknown address bar must not fall through to a page rule")
                return .newtab
            })
            XCTAssertEqual(page, .unknown)
        }
        XCTAssertTrue(Page.capture(addressBar: { nil }, page: { .newtab }).needsPage)
        XCTAssertTrue(Page.capture(addressBar: { false }, page: { nil }).needsPage)
        XCTAssertFalse(Page.capture(addressBar: { true }, page: { nil }).needsPage)
        XCTAssertFalse(Page.capture(addressBar: { false }, page: { .newtab }).needsPage)
    }

    func testMissingMalformedAndPartiallyReadableAddressMetadata() throws {
        for browser in Browser.allCases {
            XCTAssertFalse(try browser.isBrowserAddress(read: { _ in nil }, isInPage: { false }))
            XCTAssertThrowsError(try browser.isBrowserAddress(read: { _ in throw AXError.noValue }, isInPage: { false }))
            XCTAssertThrowsError(try browser.isBrowserAddress(read: { _ in 5 }, isInPage: { true }))
            XCTAssertThrowsError(try browser.isBrowserAddress(read: { _ in throw AXError.cannotComplete }, isInPage: { true }))
            XCTAssertFalse(try browser.isBrowserAddress(read: { _ in throw AXError.noValue }, isInPage: { true }))
        }
        XCTAssertTrue(try Browser.safari.isBrowserAddress(read: { _ in "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" },
                                                          isInPage: { false }))
        XCTAssertTrue(try Browser.chrome.isBrowserAddress(read: { key in
            if key == "AXDOMClassList" { return ["OmniboxViewViews"] }
            if key == Attribute.title.rawValue { return "地址和搜索栏" }
            throw AXError.cannotComplete
        }, isInPage: { false }))
        XCTAssertThrowsError(try Browser.chrome.isBrowserAddress(read: { key in
            key == "AXDOMClassList" ? ["OmniboxViewViews"] : nil
        }, isInPage: { false }))
    }

    func testInitialPageRequiresOwnerConfirmationBeforePublishing() async {
        let old = Page(url: URL(string: "https://example.com/old"), addressBar: false)
        let fresh = Page(url: URL(string: "https://example.com/new"), addressBar: false)
        for first in [SelectionAuthorization.revoked, .pendingFocus] {
            let results = PageResults([old, fresh])
            let browser = BrowserObservation(read: { _ in results.next() }, schedule: { _, action in
                AXObservationRetry.scheduleOnMain(after: 0, action: action)
            })
            let events = PassthroughSubject<BrowserEvent, Never>()
            let delivery = expectation(description: "stale initial result suppressed")
            var checks = 0
            let token = pagePublisher(browser, events, verify: {
                checks += 1
                return checks == 1 ? first : .allowed
            }).sink { sample in
                XCTAssertEqual(sample, first == .revoked ? .unknown : fresh)
                delivery.fulfill()
            }
            defer { token.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [delivery], timeout: 2)
            XCTAssertEqual(results.count, first == .revoked ? 1 : 2)
        }
    }

    func testAddressDefaultPublishesOnceWhileTheWebsiteMenuRecoversWithoutAnotherEvent() async {
        let address = Page(url: nil, addressBar: true)
        let complete = Page(url: URL(string: "https://second.example/"), addressBar: true)
        let results = PageResults([address, address, complete])
        var delays: [TimeInterval] = []
        var selections = 0
        var menu: [URL?] = []
        let restored = expectation(description: "address menu URL recovered")
        let events = PassthroughSubject<BrowserEvent, Never>()
        let changes = PassthroughSubject<AppKind?, Never>()
        let observer = BrowserObservation(read: { _ in results.next() }, schedule: { delay, action in
            XCTAssertEqual(selections, 1, "The keyboard is independent of menu metadata")
            delays.append(delay)
            return AXObservationRetry.scheduleOnMain(after: 0, action: action)
        })
        let publication = ApplicationObservation.contexts(
            observations: changes.eraseToAnyPublisher(), forcedRefreshes: Empty().eraseToAnyPublisher(),
            recordLatest: { context in
                let target = context?.ruleMenuURL(reading: observer.hasUnverifiedPage)
                menu.append(target)
                if target == complete.url { restored.fulfill() }
            }, sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { _ in selections += 1 }
        let app = NSRunningApplication.current
        let token = observer.pages(
            for: .init(pid: app.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
            retaining: app, eligible: { true }, verifyOwner: { .allowed },
            hasAddressDefault: { true }, lookup: { _ in .noMatch }
        ).sink { changes.send($0) }
        defer { token.cancel(); publication.cancel() }
        events.send((app, nil, true))
        await fulfillment(of: [restored], timeout: 1)
        XCTAssertEqual(selections, 1)
        XCTAssertEqual(menu, [nil, nil, complete.url])
        XCTAssertEqual(delays, [0.08, 0.2])
        XCTAssertFalse(observer.hasUnverifiedPage)
    }

    func testAddressBarWaitsForMissingWebsiteOnlyWhenNoAddressDefaultIsAvailable() async {
        let address = Page(url: nil, addressBar: true)
        let complete = Page(url: URL(string: "https://example.com/"), addressBar: true)
        for explicit in [true, false] {
            let results = PageResults([address, complete])
            let browser = BrowserObservation(read: { _ in results.next() }, schedule: { _, action in
                AXObservationRetry.scheduleOnMain(after: 0, action: action)
            })
            let events = PassthroughSubject<BrowserEvent, Never>()
            let delivery = expectation(description: "address bar resolution")
            var delivered: [Page] = []
            let token = pagePublisher(browser, events, hasAddressDefault: { explicit }).sink { sample in
                if delivered.isEmpty {
                    XCTAssertEqual(sample, explicit ? address : complete)
                    XCTAssertEqual(results.count, explicit ? 1 : 2)
                }
                delivered.append(sample)
                if sample == complete { delivery.fulfill() }
            }
            defer { token.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [delivery], timeout: 2)
            XCTAssertEqual(delivered, explicit ? [address, complete] : [complete])
            XCTAssertEqual(results.count, 2)
        }
    }

    func testMissingAddressMenuURLAfterInitialFocusRecoveryIsBounded() async {
        let address = Page(url: nil, addressBar: true)
        let results = PageResults([.unknown, .unknown] + Array(repeating: address, count: 4))
        var delays: [TimeInterval] = []
        let browser = BrowserObservation(read: { _ in results.next() }, schedule: { delay, action in
            delays.append(delay)
            return AXObservationRetry.scheduleOnMain(after: 0, action: action)
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        let finished = expectation(description: "metadata rechecks finish")
        let token = pagePublisher(browser, events).sink { snapshot in
            XCTAssertEqual(snapshot, address)
            if results.count == 3 { XCTAssertEqual(delays, [0.08, 0.2]) }
            if results.count == 6 { finished.fulfill() }
        }
        defer { token.cancel() }
        events.send((.current, nil, true))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(results.count, 6)
        XCTAssertEqual(delays, [0.08, 0.2, 0.08, 0.2, 0.45])
        XCTAssertFalse(browser.hasUnverifiedPage)
    }

    func testCancelledPageTimerDoesNotRetainItsSubscriberOrEligibilityOwner() async {
        let waiting = expectation(description: "unknown page")
        var stale: (() -> Void)?
        let browser = BrowserObservation(read: { _ in .unknown }, schedule: { _, action in
            stale = action
            waiting.fulfill()
            return AnyCancellable {}
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        var owner: NSObject? = NSObject()
        weak let reference = owner
        let token = pagePublisher(browser, events, eligible: { [owner] in owner != nil })
            .sink { [owner] _ in withExtendedLifetime(owner) { XCTFail("cancelled subscriber") } }
        owner = nil
        events.send((.current, nil, true))
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertNotNil(reference)
        token.cancel()
        XCTAssertNil(reference)
        stale?()
        XCTAssertFalse(browser.isReading)
    }

    func testLeavingDuringAReadSamplesTheActualSourceBeforeFinishing() async {
        let waiting = expectation(description: "unverified page with no TIS event")
        let browser = BrowserObservation(read: { _ in .unknown }, schedule: { _, _ in
            waiting.fulfill()
            return AnyCancellable {}
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        var actual = "US"
        var observed = "US"
        func sample() {
            XCTAssertTrue(browser.isReading)
            observed = actual
        }
        let checks = browser.willVerify.sink { phase in
            XCTAssertEqual(phase, .leaving)
            sample()
        }
        let token = pagePublisher(browser, events).sink { _ in XCTFail("stale page") }
        events.send((.current, nil, true))
        await fulfillment(of: [waiting], timeout: 2)
        actual = "Pinyin"
        token.cancel()
        XCTAssertEqual(observed, "Pinyin")
        XCTAssertFalse(browser.isReading)
        checks.cancel()
    }

    func testLeavingAnUnverifiedPageWithNoSourceIDCannotSelectForThePreviousSite() async {
        typealias Core = SourceReconciliationCore
        typealias Action = Core.Action<AppKind, String>
        let waiting = expectation(description: "pending second tab")
        let browser = BrowserObservation(read: { _ in .unknown }, schedule: { _, _ in
            waiting.fulfill()
            return AnyCancellable {}
        })
        var actual = "US"
        var selections: [String] = []
        var missed = 0
        let read: () -> String? = {
            if browser.hasUnverifiedPage && actual == "Pinyin" { missed += 1; return nil }
            return actual
        }
        let events = PassthroughSubject<BrowserEvent, Never>()
        let actions = Core.SerializedActionRelay<Action>(onFault: { XCTFail("\($0)") })
        let gate = Core.AutomaticContextGate<Action>(
            now: { 0 }, schedule: { _, _ in XCTFail("No late action expected"); return AnyCancellable {} },
            awaitingPage: { browser.isReading }, apply: { actions.send($0) }
        )
        let contexts = ContextSelection(gate: gate, actions: actions)
        let state = Core.states(
            actions: actions.publisher,
            initial: Core.Snapshot<AppKind, String, Bool>(appKind: nil, inputSource: actual, inputSourceChangeReason: false),
            dependencies: {
                .init(readActual: read, rule: { _ in ("US", true) }, select: { target, _, _, authorize in
                    InputSourceSwitcher.selectResolvedInputSource(
                        resolve: { target }, authorizeSelection: authorize, onSelectionAttempt: gate.recordSelectionAttempt,
                        select: { selections.append($0); actual = $0; return .accepted }
                    )
                }, noChanges: false, system: false, gate: gate, now: { 0 }, selectionFocus: { _ in .allowed })
            }, sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { _ in }
        let sample = browser.willVerify.sink { contexts.preparePage($0, read: read) }
        defer { sample.cancel(); state.cancel(); gate.cancel() }
        contexts.receive(.browser(app: .current, info: AppKind.makeBrowserInfo(
            url: URL(string: "https://first.example/"), rule: nil, isFocusedOnAddressBar: false)), focusRevision: 0)
        let token = pagePublisher(browser, events).sink { _ in XCTFail("No confirmed second page") }
        events.send((.current, .titleChanged, false))
        await fulfillment(of: [waiting], timeout: 2)
        actual = "Pinyin"
        token.cancel()
        contexts.receive(.normal(app: .current), focusRevision: 0)
        XCTAssertEqual(missed, 1)
        XCTAssertEqual(selections, ["US"])
        XCTAssertFalse(gate.hasPendingContext)
    }

    func testAddressBarWithoutURLFallsBackDespiteContinuousTitles() async {
        await verifyAddressFallback(during: .titleChanged)
    }

    func testBackgroundWindowNoiseCannotStarveAddressFallback() async {
        await verifyAddressFallback(during: .windowCreated)
        await verifyAddressFallback(during: .uiElementDestroyed)
    }

    private func verifyAddressFallback(during event: AXNotification) async {
        let events = PassthroughSubject<BrowserEvent, Never>()
        let delivered = expectation(description: "URL still missing after the bounded fallback")
        var waits: [TimeInterval] = []
        let browser = BrowserObservation(read: { _ in Page(url: nil, addressBar: true) }, schedule: { delay, work in
            waits.append(delay)
            return AXObservationRetry.scheduleOnMain(after: delay, action: work)
        })
        var results: [Page] = []
        let token = pagePublisher(browser, events, hasAddressDefault: { false }).sink { page in
            results.append(page)
            if results.count == 1 { delivered.fulfill() }
        }
        defer { token.cancel() }
        let noise = Timer.publish(every: 0.045, on: .main, in: .common).autoconnect().sink { _ in
            events.send((.current, event, false))
        }
        events.send((.current, nil, true))
        await fulfillment(of: [delivered], timeout: 2)
        noise.cancel()
        XCTAssertEqual(waits, [0.08, 0.20, 0.45])
        XCTAssertEqual(results.first, Page(url: nil, addressBar: true))
    }

    func testVerifiedBodyWithoutURLCanEnterAddressBarButUnknownFocusRemainsProtected() async {
        let address = Page(url: URL(string: "https://example.com/"), addressBar: true)
        for first in [Page.unknown, Page(url: nil, addressBar: false)] {
            let sequence = PageResults([first, address])
            let waiting = expectation(description: "initial URL pending")
            let final = expectation(description: "address focused")
            let browser = BrowserObservation(read: { _ in sequence.next() }, schedule: { _, _ in
                waiting.fulfill()
                return AnyCancellable {}
            })
            let app = NSRunningApplication.current
            let events = PassthroughSubject<BrowserEvent, Never>()
            let previous = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
                url: nil, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false))
            var choice = BrowserChoice()
            let token = browser.pages(
                for: .init(pid: app.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
                retaining: app, eligible: { true }, verifyOwner: { .allowed },
                hasAddressDefault: { true }, lookup: { _ in .noMatch }
            ).sink { context in
                XCTAssertTrue(context.getBrowserInfo()?.isFocusedOnAddressBar == true)
                XCTAssertEqual(choice.shouldApply(context, after: previous, focusRevision: browser.focusRevision),
                               first.hasKnownField)
                final.fulfill()
            }
            defer { token.cancel() }
            events.send((app, nil, true))
            await fulfillment(of: [waiting], timeout: 2)
            XCTAssertEqual(browser.confirmedPageFocus, first.hasKnownField)
            choice.externalChange(in: previous, reading: browser.isReading,
                                  focusRevision: browser.focusRevision, confirmedPageFocus: browser.confirmedPageFocus)
            events.send((app, .focusedUIElementChanged, false))
            await fulfillment(of: [final], timeout: 2)
        }
    }

    func testManualChoiceOnAnUnknownPageSurvivesUnverifiedAXEvents() async {
        for notification: AXNotification? in [nil, .titleChanged, .windowCreated, .uiElementDestroyed,
                                              .focusedWindowChanged, .mainWindowChanged, .focusedUIElementChanged] {
            await checkManualChoice(event: notification, duringMatch: false)
        }
    }

    func testManualChangeInsideRuleMatchCancelsTheStaleDefault() async {
        await checkManualChoice(event: nil, duringMatch: true)
    }

    func testUnidentifiedProtectedSampleCannotAttributeAManualChoiceToTheOutgoingPage() async {
        await checkManualChoice(event: nil, duringMatch: true, missedFinalRead: true)
    }

    private func checkManualChoice(event: AXNotification?, duringMatch: Bool, missedFinalRead: Bool = false) async {
        typealias Core = SourceReconciliationCore
        typealias Action = Core.Action<AppKind, String>
        let owner = NSRunningApplication.current
        let pages = PageResults((duringMatch ? [] : [.unknown]) + [
            Page(url: URL(string: "https://second.example/"), addressBar: false)
        ])
        let waiting = duringMatch ? nil : expectation(description: "waiting for an initial URL")
        let delivered = expectation(description: "page verified")
        var pending: (() -> Void)?
        var actual = "US"
        var writes: [String] = []
        let browser = BrowserObservation(read: { _ in pages.next() }, schedule: { _, action in
            pending = action
            waiting?.fulfill()
            return AnyCancellable {}
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        let actions = Core.SerializedActionRelay<Action>(onFault: { XCTFail("\($0)") })
        let gate = Core.AutomaticContextGate<Action>(
            now: { 0 }, schedule: { _, _ in XCTFail("Unexpected automatic retry"); return AnyCancellable {} },
            awaitingPage: { browser.isReading }, apply: { actions.send($0) }
        )
        let contexts = ContextSelection(gate: gate, actions: actions)
        let state = Core.states(actions: actions.publisher,
            initial: Core.Snapshot<AppKind, String, Bool>(appKind: nil, inputSource: actual, inputSourceChangeReason: false),
            dependencies: {
                .init(readActual: { actual }, rule: { $0.isUnresolvedWebsite ? nil : ("US", true) },
                      select: { target, _, _, authorize in
                          InputSourceSwitcher.selectResolvedInputSource(
                              resolve: { target }, authorizeSelection: authorize, onSelectionAttempt: gate.recordSelectionAttempt,
                              select: { writes.append($0); actual = $0; return .accepted }
                          )
                      }, noChanges: false, system: false, gate: gate,
                      didObserveExternalChange: { _, app in
                          contexts.externalChange(in: app, reading: browser.isReading,
                                                  focusRevision: browser.focusRevision)
                      }, now: { 0 }, enqueueLateCorrection: { actions.send(.resume($0)) },
                      selectionFocus: { _ in .allowed })
            }, sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { _ in }
        let sample = browser.willVerify.sink { phase in
            contexts.preparePage(phase, read: { missedFinalRead ? nil : actual })
        }
        let changes = PassthroughSubject<AppKind?, Never>()
        let published = ApplicationObservation.contexts(
            observations: changes.eraseToAnyPublisher(), forcedRefreshes: Empty<AppKind?, Never>().eraseToAnyPublisher(),
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { contexts.receive($0, focusRevision: browser.focusRevision) }
        let token = browser.pages(
            for: .init(pid: owner.processIdentifier, browser: .safari),
            events: events.eraseToAnyPublisher(), retaining: owner, eligible: { true },
            verifyOwner: { .allowed }, hasAddressDefault: { true }, lookup: { _ in
                XCTAssertTrue(browser.isReading)
                if duringMatch { actual = "Pinyin" }
                return .noMatch
            }
        ).sink { context in
            changes.send(context)
            contexts.pageVerified()
            delivered.fulfill()
        }
        defer { token.cancel(); sample.cancel(); published.cancel(); state.cancel(); gate.cancel() }
        changes.send(.browser(app: owner, info: AppKind.makeBrowserInfo(
            url: duringMatch ? URL(string: "https://first.example/") : nil, rule: nil,
            isFocusedOnAddressBar: false, isRuleLookupComplete: duringMatch
        )))
        events.send((owner, nil, true))
        if let waiting {
            await fulfillment(of: [waiting], timeout: 1)
            actual = "Pinyin"
            actions.send(.inputSourceChanged(actual))
            if let event { events.send((owner, event, false)) }
            if event == nil || event == .titleChanged || event == .windowCreated || event == .uiElementDestroyed { pending?() }
        }
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(actual, "Pinyin")
        XCTAssertTrue(writes.isEmpty)
        XCTAssertFalse(gate.hasPendingContext)
    }

    func testKnownAddressDefaultIsNotBlockedByTransientWebsiteMatching() async {
        let owner = NSRunningApplication.current
        let events = PassthroughSubject<BrowserEvent, Never>()
        let page = Page(url: URL(string: "https://first.example/"), addressBar: true)
        var matches = 0
        var published: [Bool] = []
        let complete = expectation(description: "menu metadata refreshed")
        let browser = BrowserObservation(read: { _ in page }, schedule: { delay, work in
            XCTAssertEqual(delay, 0.08)
            XCTAssertEqual(published, [false], "An independent address default should already be available")
            return AXObservationRetry.scheduleOnMain(after: 0, action: work)
        })
        let token = browser.pages(
            for: .init(pid: owner.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
            retaining: owner, eligible: { true }, verifyOwner: { .allowed }, hasAddressDefault: { true },
            lookup: { _ in matches += 1; return matches == 1 ? .timedOut : .noMatch }
        ).sink { app in
            XCTAssertFalse(browser.isReading)
            XCTAssertTrue(app.getBrowserInfo()?.isFocusedOnAddressBar == true)
            published.append(app.ruleMenuURL(reading: false) != nil)
            if matches == 2 { complete.fulfill() }
        }
        defer { token.cancel() }
        events.send((owner, nil, true))
        await fulfillment(of: [complete], timeout: 2)
        XCTAssertEqual(published, [false, true])
    }

    func testNewURLGetsItsOwnRetryBudgetAfterTitleOnlyNavigation() async {
        let owner = NSRunningApplication.current
        let events = PassthroughSubject<BrowserEvent, Never>()
        let first = Page(url: URL(string: "https://first.example/"), addressBar: false)
        let second = Page(url: URL(string: "https://second.example/"), addressBar: false)
        let pages = PageResults([first, first, first, second, second])
        var waits: [TimeInterval] = []
        let browser = BrowserObservation(read: { _ in pages.next() }, schedule: { delay, work in
            waits.append(delay)
            return AXObservationRetry.scheduleOnMain(after: 0, action: work)
        })
        var secondReads = 0
        let exhausted = expectation(description: "first URL exhausted")
        let recovered = expectation(description: "second URL received")
        let token = browser.pages(
            for: .init(pid: owner.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
            retaining: owner, eligible: { true }, verifyOwner: { .allowed }, hasAddressDefault: { false },
            lookup: { url in
                if url == first.url { return .timedOut }
                secondReads += 1
                return secondReads == 1 ? .timedOut : .noMatch
            }
        ).sink { app in
            if app.getBrowserInfo()?.url == first.url {
                XCTAssertTrue(app.isUnresolvedWebsite)
                exhausted.fulfill()
            } else {
                XCTAssertFalse(app.isUnresolvedWebsite)
                recovered.fulfill()
            }
        }
        defer { token.cancel() }
        events.send((owner, nil, true))
        await fulfillment(of: [exhausted], timeout: 2)
        events.send((owner, .titleChanged, false))
        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(waits, [0.08, 0.20, 0.08])
    }

    func testRuleRetriesAreBoundedAndResourceLimitsNeverScheduleWork() async {
        for failure: BrowserRule.LookupResult in [.unavailable, .timedOut, .resourceLimit] {
            var delays: [TimeInterval] = []
            let page = Page(url: URL(string: "https://example.org/"), addressBar: false)
            let browser = BrowserObservation(read: { _ in page }, schedule: { delay, action in
                delays.append(delay)
                return AXObservationRetry.scheduleOnMain(after: 0, action: action)
            })
            let owner = NSRunningApplication.current
            let events = PassthroughSubject<BrowserEvent, Never>()
            let done = expectation(description: "lookup cap")
            let token = browser.pages(
                for: .init(pid: owner.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
                retaining: owner, eligible: { true }, verifyOwner: { .allowed },
                hasAddressDefault: { true }, lookup: { _ in failure }
            ).sink { app in
                XCTAssertTrue(app.isUnresolvedWebsite)
                XCTAssertNil(app.ruleMenuURL(reading: false))
                done.fulfill()
            }
            defer { token.cancel() }
            events.send((owner, nil, true))
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(delays, failure.canRetry ? [0.08, 0.2] : [])
            XCTAssertFalse(browser.isReading)
        }
    }

    func testBrowserRecoversWithoutAnotherAXEventAndStopsAfterSuccess() async {
        let complete = Page(url: URL(string: "https://example.com/page"), addressBar: false)
        for target in [complete, Page(url: complete.url, addressBar: true), Page(url: .newtab, addressBar: false)] {
            let results = PageResults([.unknown, .unknown, target])
            var delays: [TimeInterval] = []
            let browser = BrowserObservation(read: { _ in results.next() }, schedule: { delay, action in
                delays.append(delay)
                return AXObservationRetry.scheduleOnMain(after: 0, action: action)
            })
            let events = PassthroughSubject<BrowserEvent, Never>()
            let delivered = expectation(description: "page became readable without an AX notification")
            var ownerChecks = 0
            var verifications = 0
            let verification = browser.willVerify.sink { phase in
                XCTAssertEqual(phase, .publishing)
                XCTAssertTrue(browser.isReading)
                verifications += 1
            }
            let token = pagePublisher(browser, events, verify: { ownerChecks += 1; return .allowed })
                .sink { page in
                    XCTAssertEqual(page, target)
                    XCTAssertFalse(browser.isReading)
                    delivered.fulfill()
                }
            defer { token.cancel(); verification.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [delivered], timeout: 2)
            XCTAssertEqual(delays, [0.08, 0.20])
            XCTAssertEqual(ownerChecks, 3)
            XCTAssertEqual(verifications, 1)
            XCTAssertEqual(results.count, 3)
        }
    }

    func testUnresolvedBrowserExhaustsOneFiniteSequenceAndAcceptsAFreshEvent() async {
        let target = Page(url: .newtab, addressBar: false)
        let results = PageResults(Array(repeating: .unknown, count: 7) + [target])
        var delays: [TimeInterval] = []
        let browser = BrowserObservation(read: { _ in results.next() }, schedule: { delay, action in
            delays.append(delay)
            return AXObservationRetry.scheduleOnMain(after: 0, action: action)
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        let exhausted = expectation(description: "unknown after bounded attempts")
        let resolved = expectation(description: "later focus event still works")
        var pages: [Page] = []
        let token = pagePublisher(browser, events).sink { page in
            pages.append(page)
            if page == .unknown { exhausted.fulfill() } else { resolved.fulfill() }
        }
        defer { token.cancel() }
        events.send((.current, nil, true))
        await fulfillment(of: [exhausted], timeout: 2)
        XCTAssertFalse(browser.isReading)
        XCTAssertEqual(results.count, 7)
        XCTAssertEqual(delays, [0.08, 0.20, 0.45, 1, 2, 4])
        events.send((.current, .focusedUIElementChanged, false))
        await fulfillment(of: [resolved], timeout: 2)
        XCTAssertEqual(pages, [.unknown, target])
        XCTAssertEqual(results.count, 8)
    }

    func testBrowserRetryRejectsStaleOwnerEvenWhenTheURLIsReadable() async {
        let page = Page(url: URL(string: "https://example.com"), addressBar: false)
        for next in [SelectionAuthorization.revoked, .pendingFocus] {
            let results = PageResults([.unknown, page, page])
            let browser = BrowserObservation(read: { _ in results.next() }, schedule: { _, action in
                AXObservationRetry.scheduleOnMain(after: 0, action: action)
            })
            let events = PassthroughSubject<BrowserEvent, Never>()
            let delivered = expectation(description: "only the current owner can publish")
            var verified = 0
            let token = pagePublisher(browser, events, verify: {
                verified += 1
                return verified == 2 ? next : .allowed
            }).sink { value in
                XCTAssertEqual(value, next == .revoked ? .unknown : page)
                delivered.fulfill()
            }
            defer { token.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [delivered], timeout: 2)
            XCTAssertEqual(results.count, next == .revoked ? 2 : 3)
        }
    }

    func testSupersedingAndCancellingBrowserReadRemovePendingRetries() async {
        for scenario in ["refresh", "event", "cancel", "disabled"] {
            let waiting = expectation(description: "one retry ready")
            let results = PageResults([.unknown, .init(url: .newtab, addressBar: false)])
            var staleCallback: (() -> Void)?
            var cancelled = false
            var eligible = true
            let browser = BrowserObservation(read: { _ in results.next() }, schedule: { _, action in
                staleCallback = action
                waiting.fulfill()
                return AnyCancellable { cancelled = true }
            })
            let events = PassthroughSubject<BrowserEvent, Never>()
            let expectsPage = scenario == "refresh" || scenario == "event"
            let page = expectsPage ? expectation(description: "new snapshot") : nil
            var delivered = 0
            var protectedSamples = 0
            let check = browser.willVerify.sink { _ in
                XCTAssertTrue(browser.isReading)
                protectedSamples += 1
            }
            defer { check.cancel() }
            let token = pagePublisher(browser, events, eligible: { eligible }).sink { value in
                delivered += 1
                XCTAssertEqual(value.url, .newtab)
                page?.fulfill()
            }
            defer { token.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [waiting], timeout: 2)
            XCTAssertTrue(browser.isReading)
            switch scenario {
            case "event": events.send((.current, .focusedWindowChanged, false))
            case "refresh": browser.refresh()
            case "cancel": token.cancel()
            case "disabled": eligible = false
            default: XCTFail()
            }
            staleCallback?()
            if let page { await fulfillment(of: [page], timeout: 2) }
            XCTAssertTrue(cancelled)
            XCTAssertEqual(protectedSamples, 1, scenario)
            XCTAssertFalse(browser.isReading)
            XCTAssertEqual(delivered, expectsPage ? 1 : 0)
            XCTAssertEqual(results.count, expectsPage ? 2 : 1)
        }
    }

    func testTitleReplacementSuppressesOldURLAndGuardsTheNextRead() async {
        let old = Page(url: URL(string: "https://example.com/old"), addressBar: false)
        let latest = Page(url: URL(string: "https://example.com/latest"), addressBar: false)
        let results = PageResults([old, latest])
        let started = expectation(description: "first title lookup running")
        let replacement = expectation(description: "second title lookup running")
        let delivered = expectation(description: "current page published")
        let releaseFirst = DispatchSemaphore(value: 0)
        let releaseSecond = DispatchSemaphore(value: 0)
        defer { releaseFirst.signal(); releaseSecond.signal() }
        let browser = BrowserObservation(read: { _ in
            let page = results.next()
            if page == old {
                started.fulfill()
                _ = releaseFirst.wait(timeout: .now() + 3)
            } else if page == latest {
                replacement.fulfill()
                _ = releaseSecond.wait(timeout: .now() + 3)
            }
            return page
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        var pages: [Page] = []
        let token = pagePublisher(browser, events).sink { page in
            pages.append(page)
            if page == latest { delivered.fulfill() }
        }
        defer { token.cancel() }
        events.send((.current, .titleChanged, false))
        await fulfillment(of: [started], timeout: 2)
        events.send((.current, .titleChanged, false))
        releaseFirst.signal()
        await fulfillment(of: [replacement], timeout: 2)
        XCTAssertTrue(pages.isEmpty)
        XCTAssertTrue(browser.isReading)
        releaseSecond.signal()
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(pages, [latest])
        XCTAssertFalse(browser.isReading)
        XCTAssertEqual(results.count, 2)
    }

    func testRepeatedOldPageCannotReleaseAManualChoiceWhileNewerNavigationIsQueued() async {
        let first = Page(url: URL(string: "https://first.example/"), addressBar: false)
        let second = Page(url: URL(string: "https://second.example/"), addressBar: false)
        let results = PageResults([first, first, second])
        let started = expectation(description: "first A read")
        let repeated = expectation(description: "second A read")
        let finished = expectation(description: "final B published")
        let firstRelease = DispatchSemaphore(value: 0)
        let secondRelease = DispatchSemaphore(value: 0)
        defer { firstRelease.signal(); secondRelease.signal() }
        let browser = BrowserObservation(read: { _ in
            let value = results.next()
            if results.count == 1 {
                started.fulfill()
                _ = firstRelease.wait(timeout: .now() + 3)
            } else if results.count == 2 {
                repeated.fulfill()
                _ = secondRelease.wait(timeout: .now() + 3)
            }
            return value
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        let owner = NSRunningApplication.current
        let context = AppKind.browser(app: owner, info: AppKind.makeBrowserInfo(
            url: first.url, rule: nil, isFocusedOnAddressBar: false))
        var choice = BrowserChoice()
        var applied = false
        let token = browser.pages(
            for: .init(pid: owner.processIdentifier, browser: .safari), events: events.eraseToAnyPublisher(),
            retaining: owner, eligible: { true }, verifyOwner: { .allowed },
            hasAddressDefault: { true }, lookup: { _ in .noMatch }
        ).sink { app in
            if !context.isSameAppOrWebsite(with: app, detectAddressBar: true) {
                applied = choice.shouldApply(app, after: context, focusRevision: browser.focusRevision)
            }
            if !browser.hasUnverifiedPage { choice.verified(app) }
            if app.getBrowserInfo()?.url == second.url { finished.fulfill() }
        }
        defer { token.cancel() }
        events.send((owner, .windowCreated, false))
        await fulfillment(of: [started], timeout: 2)
        events.send((owner, .uiElementDestroyed, false))
        firstRelease.signal()
        await fulfillment(of: [repeated], timeout: 2)
        events.send((owner, .titleChanged, false))
        choice.externalChange(in: context, reading: browser.isReading, focusRevision: browser.focusRevision)
        secondRelease.signal()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertFalse(applied)
        XCTAssertFalse(browser.isReading)
    }

    func testContinuousTitlesCanConfirmAStablePageAndCancellationReleasesTheQueue() async {
        let page = Page(url: .newtab, addressBar: false)
        let results = PageResults([page, page, page])
        let started = expectation(description: "first title lookup running")
        let second = expectation(description: "second sample running")
        let delivered = expectation(description: "stable page published")
        let firstRelease = DispatchSemaphore(value: 0)
        let secondRelease = DispatchSemaphore(value: 0)
        defer { firstRelease.signal(); secondRelease.signal() }
        let browser = BrowserObservation(read: { _ in
            let value = results.next()
            if results.count == 1 {
                started.fulfill()
                _ = firstRelease.wait(timeout: .now() + 3)
            } else if results.count == 2 {
                second.fulfill()
                _ = secondRelease.wait(timeout: .now() + 3)
            }
            return value
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        var pages: [Page] = []
        let token = pagePublisher(browser, events).sink { value in
            if pages.isEmpty { delivered.fulfill() }
            pages.append(value)
        }
        events.send((.current, .titleChanged, false))
        await fulfillment(of: [started], timeout: 2)
        for _ in 0..<100 { events.send((.current, .titleChanged, false)) }
        firstRelease.signal()
        await fulfillment(of: [second], timeout: 2)
        for _ in 0..<100 { events.send((.current, .titleChanged, false)) }
        secondRelease.signal()
        await fulfillment(of: [delivered], timeout: 2)
        token.cancel()
        XCTAssertFalse(browser.isReading)
        XCTAssertEqual(pages.first, page)
        XCTAssertTrue((2...3).contains(results.count))
    }

    func testBlockedBrowserReadDoesNotRetainCancelledOwner() async {
        let entered = expectation(description: "read blocked")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reader = LatestLookup<Int, Int> { number in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return number
        }
        var owner: NSObject? = NSObject()
        weak let reference = owner
        reader.submit(1) { [owner] _ in withExtendedLifetime(owner) { XCTFail("Cancelled") } }
        owner = nil
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertNotNil(reference)
        reader.cancel()
        XCTAssertNil(reference)
    }

    func testBrowserWorkDeduplicatesBurstAndRejectsStaleOrCancelledResults() async {
        let began = expectation(description: "first read")
        let second = expectation(description: "latest snapshot")
        let reader = LatestLookup<Int, Int> { index in
            if index == 0 { began.fulfill() }
            return index
        }
        reader.submit(0) { _ in XCTFail("Superseded browser lookup") }
        for number in 1..<1_000 {
            reader.submit(number) { _ in XCTFail("Intermediate lookup should have been discarded") }
        }
        reader.submit(1_000) { value in
            XCTAssertEqual(value, 1_000)
            second.fulfill()
        }
        await fulfillment(of: [began, second], timeout: 2)
        reader.submit(-1) { _ in XCTFail("Cancelled lookup") }
        reader.cancel()
        let final = expectation(description: "after cancel")
        reader.submit(2_000) { value in XCTAssertEqual(value, 2_000); final.fulfill() }
        await fulfillment(of: [final], timeout: 2)
    }
}
