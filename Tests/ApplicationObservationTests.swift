import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class ApplicationObservationTests: XCTestCase {
    func testInitialBrowserIsObservedWithoutActivationEvent() {
        let configuration = CurrentValueSubject<Bool, Never>(true)
        let activations = PassthroughSubject<Void, Never>()
        let tabs = PassthroughSubject<String, Never>()
        var subscriptions = 0
        var values: [String] = []
        let token = ApplicationObservation.updates(
            configurations: configuration.eraseToAnyPublisher(),
            events: { _ in activations.eraseToAnyPublisher() },
            currentApplication: { _ in "browser" },
            observe: { app, _ in
                subscriptions += 1
                return tabs.prepend(app).eraseToAnyPublisher()
            }
        ).sink { values.append($0) }
        defer { token.cancel() }

        tabs.send("second tab")
        XCTAssertEqual(subscriptions, 1)
        XCTAssertEqual(values, ["browser", "second tab"])
    }

    func testSameApplicationWorkspaceEventRefreshesWindowAndCancelsOldObserver() {
        let events = PassthroughSubject<Void, Never>()
        let windowChanges = PassthroughSubject<String, Never>()
        var currentWindow = "first window"
        var values: [String] = []
        var cancellations = 0
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in events.eraseToAnyPublisher() },
            currentApplication: { _ in "same browser process" },
            observe: { _, _ in
                windowChanges.prepend(currentWindow)
                    .handleEvents(receiveCancel: { cancellations += 1 })
                    .eraseToAnyPublisher()
            }
        ).sink { values.append($0) }
        defer { token.cancel() }

        currentWindow = "window on another Space"
        events.send(())
        XCTAssertEqual(values, ["first window", "window on another Space"])
        XCTAssertEqual(cancellations, 1)
        windowChanges.send("new tab after wake")
        XCTAssertEqual(values.last, "new tab after wake")
    }

    func testBrowserNotificationBurstKeepsLatestWithoutQueryingEveryEvent() async {
        let changes = PassthroughSubject<Int, Never>()
        var values: [Int] = []
        let latest = expectation(description: "latest browser snapshot")
        let token = ApplicationObservation.coalescedChanges(changes.eraseToAnyPublisher())
            .sink {
                values.append($0)
                if $0 == 99 { latest.fulfill() }
            }
        defer { token.cancel() }

        for value in 0..<100 { changes.send(value) }
        await fulfillment(of: [latest], timeout: 2)
        XCTAssertEqual(values.last, 99)
        XCTAssertLessThanOrEqual(values.count, 2)
    }

    func testLeavingBrowserCancelsPendingCoalescedSnapshot() async {
        let changes = PassthroughSubject<Int, Never>()
        var values: [Int] = []
        let first = expectation(description: "first snapshot")
        let token = ApplicationObservation.coalescedChanges(changes.eraseToAnyPublisher())
            .sink { values.append($0); first.fulfill() }
        changes.send(1)
        await fulfillment(of: [first], timeout: 2)

        changes.send(2)
        token.cancel()
        let drained = expectation(description: "pending timer drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 2)
        XCTAssertEqual(values, [1])
    }

    func testConfigurationChangesCancelAndReseedObservers() {
        let configuration = CurrentValueSubject<Bool, Never>(true)
        let activations = PassthroughSubject<Void, Never>()
        let tabs = PassthroughSubject<String, Never>()
        var subscriptions = 0
        var cancellations = 0
        var values: [String] = []
        let token = ApplicationObservation.updates(
            configurations: configuration.eraseToAnyPublisher(),
            events: { _ in activations.eraseToAnyPublisher() },
            currentApplication: { _ in "browser" },
            observe: { app, permitted -> AnyPublisher<String, Never> in
                guard permitted else { return Just("app-only").eraseToAnyPublisher() }
                subscriptions += 1
                return tabs.prepend(app).handleEvents(receiveCancel: { cancellations += 1 }).eraseToAnyPublisher()
            }
        ).sink { values.append($0) }

        configuration.send(false)
        tabs.send("must not be delivered")
        configuration.send(true)
        configuration.send(true)
        tabs.send("new tab")
        XCTAssertEqual(values, ["browser", "app-only", "browser", "new tab"])
        XCTAssertEqual(subscriptions, 2)
        XCTAssertEqual(cancellations, 1)
        token.cancel()
        XCTAssertEqual(cancellations, 2)
    }

    func testLosingCurrentApplicationCancelsPreviousObserver() {
        let activations = PassthroughSubject<Void, Never>()
        let changes = PassthroughSubject<String, Never>()
        var current: String? = "browser"
        var values: [String] = []
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in activations.eraseToAnyPublisher() },
            currentApplication: { _ in current },
            observe: { _, _ in changes.eraseToAnyPublisher() }
        ).sink { values.append($0) }
        defer { token.cancel() }
        changes.send("before")
        current = nil
        activations.send(())
        changes.send("stale")
        XCTAssertEqual(values, ["before"])
    }
}
