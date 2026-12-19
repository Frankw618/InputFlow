import AppKit
import AXSwift
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class FocusRecoveryTests: XCTestCase {
    private typealias Observer = FloatingApplicationObserver<String>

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
                        cache: { _, _ in }, noChanges: false, system: false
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
