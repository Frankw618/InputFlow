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
        return browser.snapshots(for: .init(pid: app.processIdentifier, browser: .Safari),
                                 events: events.eraseToAnyPublisher(), retaining: app,
                                 eligible: eligible, verifyOwner: verify, hasAddressDefault: hasAddressDefault)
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
        XCTAssertTrue(try Browser.Safari.isBrowserAddress(read: { _ in "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" },
                                                          isInPage: { false }))
        XCTAssertTrue(try Browser.Chrome.isBrowserAddress(read: { key in
            if key == "AXDOMClassList" { return ["OmniboxViewViews"] }
            if key == Attribute.title.rawValue { return "地址和搜索栏" }
            throw AXError.cannotComplete
        }, isInPage: { false }))
        XCTAssertThrowsError(try Browser.Chrome.isBrowserAddress(read: { key in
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
            let token = pagePublisher(browser, events, hasAddressDefault: { explicit }).sink { sample in
                XCTAssertEqual(sample, explicit ? address : complete)
                delivery.fulfill()
            }
            defer { token.cancel() }
            events.send((.current, nil, true))
            await fulfillment(of: [delivery], timeout: 2)
            XCTAssertEqual(results.count, explicit ? 1 : 2)
        }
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

    func testLeavingDuringAReadSamplesTheActualSourceBeforeReleasingOldHistory() async {
        let waiting = expectation(description: "unverified page with no TIS event")
        let browser = BrowserObservation(read: { _ in .unknown }, schedule: { _, _ in
            waiting.fulfill()
            return AnyCancellable {}
        })
        let events = PassthroughSubject<BrowserEvent, Never>()
        var actual = "US"
        var observed = "US"
        var previousHistory = "US"
        func sample() {
            if observed != actual && !browser.isReading { previousHistory = actual }
            observed = actual
        }
        let checks = browser.willVerify.sink { sample() }
        let token = pagePublisher(browser, events).sink { _ in XCTFail("stale page") }
        events.send((.current, nil, true))
        await fulfillment(of: [waiting], timeout: 2)
        actual = "Pinyin"
        token.cancel()
        XCTAssertEqual(observed, "Pinyin")
        XCTAssertFalse(browser.isReading)
        sample()
        XCTAssertEqual(previousHistory, "US")
        checks.cancel()
    }

    func testBrowserRecoversWithoutAnotherAXEventAndStopsAfterSuccess() async {
        let complete = Page(url: URL(string: "https://example.com/page"), addressBar: false)
        for target in [complete, Page(url: nil, addressBar: true), Page(url: .newtab, addressBar: false)] {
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
            let verification = browser.willVerify.sink {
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
            let check = browser.willVerify.sink {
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
