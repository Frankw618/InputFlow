import Combine
import CombineExt
import AXSwift
import XCTest
@testable import Input_Source_Pro

@MainActor
final class ApplicationObservationTests: XCTestCase {
    func testRepeatedContextReplacementCancelsAndReleasesPreviousObservation() {
        let events = PassthroughSubject<Void, Never>()
        var current: String? = "initial"
        var activeObservations = 0
        var peakObservations = 0
        var cancellations = 0
        var probes: [WeakObservationResource] = []
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in events.eraseToAnyPublisher() },
            currentApplication: { _ in current },
            observe: { app, _ in
                // Use the same callback adapter as watchAX, with an isolated
                // resource taking the place of the real system observer.
                AnyPublisher<String, Never>.create { observer in
                    let resource = ObservationResource()
                    probes.append(WeakObservationResource(resource))
                    activeObservations += 1
                    peakObservations = max(peakObservations, activeObservations)
                    observer.send(app)
                    return AnyCancellable {
                        withExtendedLifetime(resource) {
                            activeObservations -= 1
                            cancellations += 1
                        }
                    }
                }
            }
        ).sink { _ in }

        for id in 1...1_000 {
            current = "app-\(id)"
            events.send(())
        }
        XCTAssertEqual(activeObservations, 1)
        XCTAssertEqual(peakObservations, 1)
        XCTAssertTrue(probes.dropLast().allSatisfy { $0.value == nil })

        current = nil
        events.send(())
        token.cancel()
        XCTAssertEqual(activeObservations, 0)
        XCTAssertEqual(cancellations, 1_001)
        XCTAssertTrue(probes.allSatisfy { $0.value == nil })
    }

    func testPanelFocusOverridesFrontmostHostIncludingInputFlowSettings() {
        for host in ["com.openai.codex", "com.frank.InputFlow"] {
            XCTAssertEqual(ApplicationObservation.currentApplication(
                frontmost: host, usesAccessibility: true, readFocused: { "com.apple.campo" }
            ), "com.apple.campo")
        }
    }

    func testMissingAccessibilityFocusFallsBackToFrontmostApplication() {
        XCTAssertEqual(ApplicationObservation.currentApplication(
            frontmost: "host", usesAccessibility: true, readFocused: { nil }
        ), "host")
    }

    func testDisabledEnhancedModeDoesNotReadAccessibilityFocus() {
        XCTAssertEqual(ApplicationObservation.currentApplication(
            frontmost: "host", usesAccessibility: false,
            readFocused: { XCTFail("Disabled mode must not query Accessibility"); return "panel" }
        ), "host")
    }

    func testRemovingFloatingApplicationCancelsObserverAndPendingFocusRecheck() async {
        let apps = CurrentValueSubject<[String], Never>(["com.apple.campo"])
        let events = PassthroughSubject<Void, Never>()
        var cancellations = 0
        var updates = 0
        let first = expectation(description: "initial focus check")
        let stale = expectation(description: "removed app must not trigger delayed checks")
        stale.isInverted = true
        let token = ApplicationObservation.floatingWindowChanges(
            applications: apps.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, _ in
                events.handleEvents(receiveCancel: { cancellations += 1 }).eraseToAnyPublisher()
            }
        ).sink {
            updates += 1
            if updates == 1 { first.fulfill() } else { stale.fulfill() }
        }
        defer { token.cancel() }

        events.send(())
        await fulfillment(of: [first], timeout: 1)
        apps.send([])
        events.send(())
        await fulfillment(of: [stale], timeout: 0.2)
        XCTAssertEqual(cancellations, 1)
    }

    func testEudicQuickSearchIsObservedAlongsideLightPeekAndSpotlight() {
        let applications = CurrentValueSubject<[String], Never>([
            "com.eusoft.eudic", "com.eusoft.eudic.LightPeek", "com.apple.campo",
            "com.apple.Spotlight", "com.apple.Safari",
        ])
        var observed: [String] = []
        let token = ApplicationObservation.floatingWindowChanges(
            applications: applications.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { app, _ in
                observed.append(app)
                return Empty().eraseToAnyPublisher()
            }
        ).sink { _ in }
        defer { token.cancel() }

        XCTAssertEqual(observed, [
            "com.eusoft.eudic", "com.eusoft.eudic.LightPeek", "com.apple.campo", "com.apple.Spotlight",
        ])
    }

    func testReusedSpotlightPanelRefreshesOnFocusWithoutBeingCreatedAgain() async {
        let focus = PassthroughSubject<AXNotification, Never>()
        let refreshed = expectation(description: "reused panel focus is observed")
        let token = ApplicationObservation.floatingWindowChanges(
            applications: Just(["com.apple.campo"]).eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, notifications in
                focus.filter { notifications.contains($0) }.map { _ in () }.eraseToAnyPublisher()
            }
        ).first().sink { refreshed.fulfill() }
        defer { token.cancel() }

        focus.send(.focusedUIElementChanged)
        await fulfillment(of: [refreshed], timeout: 1)
    }

    func testFloatingWindowCreationRechecksAfterFocusOwnershipSettles() async {
        let events = PassthroughSubject<AXNotification, Never>()
        var focusedApplication = "host"
        var observations: [String] = []
        let resolved = expectation(description: "focus becomes available after window creation")
        let token = ApplicationObservation.floatingWindowChanges(
            applications: Just(["com.apple.campo"]).eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, notifications in
                events.filter { notifications.contains($0) }.map { _ in () }.eraseToAnyPublisher()
            }
        ).sink {
            observations.append(focusedApplication)
            if focusedApplication == "panel" { resolved.fulfill() }
        }
        defer { token.cancel() }

        events.send(.windowCreated)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { focusedApplication = "panel" }
        await fulfillment(of: [resolved], timeout: 1)
        XCTAssertEqual(observations.first, "host")
        XCTAssertEqual(observations.last, "panel")
    }

    func testInitialBrowserIsObservedWithoutActivationEvent() {
        let configuration = CurrentValueSubject<Bool, Never>(true)
        let activations = PassthroughSubject<Void, Never>()
        let tabs = PassthroughSubject<String, Never>()
        var subscriptions = 0
        var values: [String?] = []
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
        var values: [String?] = []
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
        var values: [String?] = []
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
        var values: [String?] = []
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
        XCTAssertEqual(values, ["before", nil])
    }

    func testReturningToSameApplicationAfterFocusGapPublishesAgain() {
        let events = PassthroughSubject<Void, Never>()
        var current: String? = "app"
        var observed: [String?] = []
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in events.eraseToAnyPublisher() },
            currentApplication: { _ in current },
            observe: { app, _ in Just(app).eraseToAnyPublisher() }
        ).removeDuplicates().sink { observed.append($0) }
        defer { token.cancel() }

        current = nil
        events.send(())
        current = "app"
        events.send(())
        XCTAssertEqual(observed, ["app", nil, "app"])
    }

    private final class ObservationResource {}

    private final class WeakObservationResource {
        weak var value: ObservationResource?
        init(_ value: ObservationResource) { self.value = value }
    }
}
