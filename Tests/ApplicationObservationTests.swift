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
        activations.send(())
        XCTAssertEqual(subscriptions, 1)
        XCTAssertEqual(values, ["browser", "second tab"])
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
