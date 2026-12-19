import Combine
import CombineExt
import AXSwift
import XCTest
@testable import Input_Source_Pro

@MainActor
final class ApplicationObservationTests: XCTestCase {
    func testForcedUnresolvedRefreshAllowsTheSameWebsiteToRecover() {
        let observations = PassthroughSubject<ContextSnapshot?, Never>()
        let refreshes = PassthroughSubject<ContextSnapshot?, Never>()
        let resolved = ContextSnapshot(url: "https://example.com", isComplete: true)
        let unresolved = ContextSnapshot(url: nil, isComplete: false)
        var values: [ContextSnapshot?] = []
        let token = ApplicationObservation.contexts(
            observations: observations.eraseToAnyPublisher(),
            forcedRefreshes: refreshes.eraseToAnyPublisher(),
            sameContext: { $0 == $1 }
        ).sink { values.append($0) }
        defer { token.cancel() }

        observations.send(resolved)
        refreshes.send(unresolved)
        observations.send(resolved)

        XCTAssertEqual(values, [resolved, unresolved, resolved])
    }

    func testRuleRefreshAlwaysPublishesAndBecomesTheObservationBaseline() {
        let observations = PassthroughSubject<String?, Never>()
        let refreshes = PassthroughSubject<String?, Never>()
        var values: [String?] = []
        let token = ApplicationObservation.contexts(
            observations: observations.eraseToAnyPublisher(),
            forcedRefreshes: refreshes.eraseToAnyPublisher(),
            sameContext: { $0 == $1 }
        ).sink { values.append($0) }
        defer { token.cancel() }

        observations.send("first website")
        observations.send("first website")
        refreshes.send("first website")
        refreshes.send("first website")
        refreshes.send("second website")
        observations.send("first website")

        XCTAssertEqual(values, [
            "first website", "first website", "first website", "second website", "first website",
        ])
    }

    func testLosingContextThroughAForcedRefreshDoesNotHideItsRecovery() {
        let observations = PassthroughSubject<String?, Never>()
        let refreshes = PassthroughSubject<String?, Never>()
        var values: [String?] = []
        let token = ApplicationObservation.contexts(
            observations: observations.eraseToAnyPublisher(),
            forcedRefreshes: refreshes.eraseToAnyPublisher(),
            sameContext: { $0 == $1 }
        ).sink { values.append($0) }
        defer { token.cancel() }

        observations.send("browser")
        refreshes.send(nil)
        observations.send("browser")
        observations.send("browser")

        XCTAssertEqual(values, ["browser", nil, "browser"])
    }

    func testBrowserInitialSnapshotsBracketRegistrationAfterActivation() {
        let observations = PassthroughSubject<(application: String, isInitial: Bool), Never>()
        var steps: [String] = []
        var subscriptions = 0
        let token = ApplicationObservation.browserChanges(
            observations.handleEvents(receiveSubscription: { _ in subscriptions += 1 }).eraseToAnyPublisher()
        ).sink { steps.append("snapshot:\($0)") }
        let initial = AXObservationInitialRefresh() {
            observations.send(("browser", true))
        }
        let session = AXObservationSession<String>()
        defer { initial.cancel(); session.cancel(); token.cancel() }

        steps.append("activate accessibility")
        initial.start()
        session.start(
            registerApplication: { steps.append("register application"); return .connected() },
            currentWindow: { "window" },
            registerWindow: { _ in steps.append("register window"); return .connected() },
            registrationDidFinish: initial.didFinishRegistration
        )

        XCTAssertEqual(steps, [
            "activate accessibility", "snapshot:browser", "register application", "register window",
            "snapshot:browser",
        ])
        XCTAssertEqual(subscriptions, 1, "Splitting initial and coalesced events must share one AX session")
    }

    func testResolvedInitialPageIsRecheckedAfterFirstSuccessfulRegistration() {
        let observations = PassthroughSubject<(application: String, isInitial: Bool), Never>()
        var page = "page-a"
        var snapshots: [String] = []
        let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher())
            .sink { snapshots.append($0) }
        let initial = AXObservationInitialRefresh() {
            observations.send((page, true))
        }
        let session = AXObservationSession<String>()
        defer { initial.cancel(); session.cancel(); token.cancel() }

        initial.start()
        session.start(
            registerApplication: {
                // Navigation before subscription cannot produce a notification
                // for this observer, even when all registrations then succeed.
                page = "page-b"
                return .connected()
            },
            currentWindow: { "window" }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
        )

        XCTAssertEqual(snapshots, ["page-a", "page-b"])
    }

    func testBrowserFailedRegistrationSamplesAndLateSuccessSamplesAgain() {
        for throwsFailure in [false, true] {
            let scheduler = RegistrationScheduler()
            let observations = PassthroughSubject<(application: String, isInitial: Bool), Never>()
            var page = "unresolved browser"
            var snapshots: [String] = []
            var attempts = 0
            let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher())
                .sink { snapshots.append($0) }
            let initial = AXObservationInitialRefresh() {
                observations.send((page, true))
            }
            let session = AXObservationSession<String>(schedule: scheduler.schedule)
            defer { initial.cancel(); session.cancel(); token.cancel() }

            initial.start()
            session.start(
                registerApplication: {
                    attempts += 1
                    if attempts == 1 {
                        if throwsFailure { throw AXError.cannotComplete }
                        return .retry
                    }
                    return .connected()
                },
                currentWindow: { nil }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
            )
            XCTAssertEqual(snapshots, ["unresolved browser"])
            page = "resolved browser"
            scheduler.run()
            initial.didFinishRegistration(true)

            XCTAssertEqual(snapshots, ["unresolved browser", "resolved browser"])
            XCTAssertEqual(attempts, 2)
        }
    }

    func testBrowserObserverCreationRecoveryDoesNotRepeatTheEarlySnapshot() {
        let observations = PassthroughSubject<(application: String, isInitial: Bool), Never>()
        var snapshots = 0
        let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher())
            .sink { _ in snapshots += 1 }
        let initial = AXObservationInitialRefresh() {
            observations.send(("browser", true))
        }
        defer { initial.cancel(); token.cancel() }

        initial.start()
        initial.didFinishRegistration(false)
        initial.start()
        XCTAssertEqual(snapshots, 1)
        initial.didFinishRegistration(true)
        XCTAssertEqual(snapshots, 2)
    }

    func testUnresolvedInitialPageReceivesOnePostRegistrationSnapshot() {
        let observations = PassthroughSubject<(application: ContextSnapshot, isInitial: Bool), Never>()
        var page = ContextSnapshot(url: nil, isComplete: false)
        var snapshots: [ContextSnapshot] = []
        let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher())
            .sink { snapshots.append($0) }
        let initial = AXObservationInitialRefresh() {
            observations.send((page, true))
        }
        let session = AXObservationSession<String>()
        defer { initial.cancel(); session.cancel(); token.cancel() }

        initial.start()
        session.start(
            registerApplication: {
                page = ContextSnapshot(url: "https://example.com", isComplete: true)
                return .connected()
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
        )
        initial.didFinishRegistration(true)

        XCTAssertEqual(snapshots, [ContextSnapshot(url: nil, isComplete: false), page])
    }

    func testCancellingBrowserObservationSuppressesPendingChangesAndRecovery() async {
        let observations = PassthroughSubject<(application: String, isInitial: Bool), Never>()
        var snapshots: [String] = []
        let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher())
            .sink { snapshots.append($0) }
        let initial = AXObservationInitialRefresh() {
            observations.send(("old browser", true))
        }
        initial.start()
        observations.send(("pending old browser event", false))
        token.cancel()
        initial.cancel()
        initial.didFinishRegistration(false)
        initial.didFinishRegistration(true)
        observations.send(("old browser after cancellation", true))
        let settled = expectation(description: "cancelled browser callbacks drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 1)

        XCTAssertEqual(snapshots, ["old browser"])
    }

    func testCancellingBrowserObservationCancelsUpstreamAndReleasesItsOwner() {
        var owner: ObservationResource? = ObservationResource()
        weak let observedOwner = owner
        var cancellations = 0
        var snapshots: [String] = []
        let observations = AnyPublisher<(application: String, isInitial: Bool), Never>.create { [weak owner] observer in
            guard let owner else {
                XCTFail("The caller keeps the owner alive until subscription")
                return AnyCancellable {}
            }
            observer.send(("browser", true))
            return AnyCancellable {
                withExtendedLifetime(owner) { cancellations += 1 }
            }
        }
        var token: AnyCancellable? = ApplicationObservation.browserChanges(observations)
            .sink { snapshots.append($0) }
        owner = nil

        XCTAssertEqual(snapshots, ["browser"])
        XCTAssertNotNil(observedOwner, "The active upstream owns its observation resources")
        token?.cancel()
        token = nil

        XCTAssertEqual(cancellations, 1, "Cancelling the browser must reach its AX upstream")
        XCTAssertNil(observedOwner, "A cancelled browser must release its observation resources")
    }

    func testBrowserOwnerSurvivesPublisherCreationDeferredStartupAndRegistrationRetry() {
        let scheduler = RegistrationScheduler()
        var owner: ObservationResource? = ObservationResource()
        weak let observedOwner = owner
        var attempts = 0
        var cancellations = 0
        var snapshots: [String] = []
        var publisher: AnyPublisher<String, Never>? = ApplicationObservation.browserChanges(
            deferredBrowserObservations(owner: owner!, scheduler: scheduler, attempt: {
                attempts += 1
                return attempts > 1
            }, cancel: { cancellations += 1 }),
            retaining: owner
        )
        owner = nil
        XCTAssertNotNil(observedOwner, "The publisher must own the application before subscription")

        var token: AnyCancellable? = publisher?.sink { snapshots.append($0) }
        publisher = nil
        XCTAssertNotNil(observedOwner, "The subscription must own the application before queued startup")
        XCTAssertEqual(attempts, 0)
        scheduler.run()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(snapshots, ["browser"])
        XCTAssertNotNil(observedOwner, "An unsuccessful registration must retain the owner for its retry")
        scheduler.run()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(snapshots, ["browser", "browser"])

        token?.cancel()
        token = nil
        XCTAssertEqual(cancellations, 1)
        XCTAssertNil(observedOwner)
        XCTAssertNil(scheduler.pendingAction)
    }

    func testCancellingBrowserBeforeDeferredStartupReleasesOwnerAndRejectsQueuedStart() {
        let scheduler = RegistrationScheduler()
        var owner: ObservationResource? = ObservationResource()
        weak let observedOwner = owner
        var attempts = 0
        var token: AnyCancellable? = ApplicationObservation.browserChanges(
            deferredBrowserObservations(owner: owner!, scheduler: scheduler, attempt: {
                attempts += 1
                return true
            }, cancel: { XCTFail("A cancelled startup must never register") }),
            retaining: owner
        ).sink { _ in XCTFail("A cancelled startup must not publish a snapshot") }
        owner = nil
        let queuedStart = scheduler.pendingAction
        XCTAssertNotNil(observedOwner)
        XCTAssertNotNil(queuedStart)

        token?.cancel()
        token = nil
        XCTAssertNil(observedOwner, "A stale queued callback must not retain the application")
        XCTAssertNil(scheduler.pendingAction)
        queuedStart?()
        scheduler.run()
        XCTAssertEqual(attempts, 0)
    }

    func testReplacingBrowserThroughUpdatesCancelsPreviousUpstreamAndReleasesItsOwner() {
        let activations = PassthroughSubject<Void, Never>()
        let firstScheduler = RegistrationScheduler()
        let secondScheduler = RegistrationScheduler()
        var current = "A"
        weak var firstOwner: ObservationResource?
        weak var secondOwner: ObservationResource?
        var cancellations: [String] = []
        var snapshots: [String?] = []
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in activations.eraseToAnyPublisher() },
            currentApplication: { _, _ in current },
            observe: { [self] app, _ in
                let owner = ObservationResource()
                if app == "A" { firstOwner = owner } else { secondOwner = owner }
                return ApplicationObservation.browserChanges(
                    deferredBrowserObservations(
                        owner: owner, application: app,
                        scheduler: app == "A" ? firstScheduler : secondScheduler,
                        attempt: { true }, cancel: { cancellations.append(app) }
                    ),
                    retaining: owner
                )
            }
        ).sink { snapshots.append($0) }
        firstScheduler.run()
        XCTAssertNotNil(firstOwner)
        XCTAssertEqual(snapshots, ["A", "A"])

        current = "B"
        activations.send(())
        XCTAssertEqual(cancellations, ["A"])
        XCTAssertNil(firstOwner, "switchToLatest must release the previous browser observation")
        XCTAssertNotNil(secondOwner)
        secondScheduler.run()
        XCTAssertEqual(snapshots, ["A", "A", "B", "B"])

        token.cancel()
        XCTAssertEqual(cancellations, ["A", "B"])
        XCTAssertNil(secondOwner)
    }

    func testBrowserRealEventBurstUsesTheSharedCoalescingPath() async {
        let observations = PassthroughSubject<(application: Int, isInitial: Bool), Never>()
        var snapshots: [Int] = []
        let latest = expectation(description: "latest real browser event")
        let token = ApplicationObservation.browserChanges(observations.eraseToAnyPublisher()).sink {
            snapshots.append($0)
            if $0 == 99 { latest.fulfill() }
        }
        defer { token.cancel() }

        observations.send((-1, true))
        XCTAssertEqual(snapshots, [-1], "Initial snapshots do not wait for the throttle")
        for event in 0..<100 { observations.send((event, false)) }
        await fulfillment(of: [latest], timeout: 1)

        XCTAssertEqual(snapshots.first, -1)
        XCTAssertEqual(snapshots.last, 99)
        XCTAssertLessThanOrEqual(snapshots.count, 3)
    }

    func testFocusedFloatingApplicationExitRefreshesHostWithoutAXOrWorkspaceEvent() {
        let apps = CurrentValueSubject<[String], Never>(["com.apple.campo"])
        let axEvents = PassthroughSubject<Void, Never>()
        var current = "com.apple.campo"
        var contexts: [String?] = []
        let floatingChanges = ApplicationObservation.floatingWindowChanges(
            applications: apps.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, _ in axEvents.map { AXNotification.focusedUIElementChanged as AXNotification? }.eraseToAnyPublisher() }
        )
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in floatingChanges }, currentApplication: { _, _ in current },
            observe: { app, _ in Just(app).eraseToAnyPublisher() }
        ).sink { contexts.append($0) }
        defer { token.cancel() }

        current = "host"
        apps.send([])

        XCTAssertEqual(contexts, ["com.apple.campo", "host"])
    }

    func testFloatingApplicationMembershipRefreshIgnoresUnrelatedAppChanges() {
        let apps = CurrentValueSubject<[String], Never>(["com.apple.campo"])
        var refreshes = 0
        let token = ApplicationObservation.floatingWindowChanges(
            applications: apps.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, _ in Empty().eraseToAnyPublisher() }
        ).sink { _ in refreshes += 1 }
        defer { token.cancel() }

        XCTAssertEqual(refreshes, 0, "The context pipeline already supplies its initial snapshot")
        apps.send(["com.apple.campo", "com.example.editor"])
        XCTAssertEqual(refreshes, 0)
        apps.send(["com.example.editor"])
        XCTAssertEqual(refreshes, 1)
        apps.send(["com.example.editor", "com.apple.campo"])
        XCTAssertEqual(refreshes, 2)
    }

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
            currentApplication: { _, _ in current },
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
            let decision = FocusResolver.resolve(frontmost: host, usesAccessibility: true,
                readApplication: { .focused("com.apple.campo") }, readElement: { .missing },
                isPanel: { $0 == "com.apple.campo" }, checkingPanel: true)
            guard case .confirmed("com.apple.campo") = decision else { return XCTFail() }
        }
    }

    func testMissingApplicationFocusUsesSystemElementBeforeHostFallback() {
        let decision = FocusResolver.resolve(frontmost: "host", usesAccessibility: true,
            readApplication: { .missing }, readElement: { .focused("panel") },
            isPanel: { $0 == "panel" }, checkingPanel: true)
        guard case .confirmed("panel") = decision else { return XCTFail() }
    }

    func testMissingPermissionDoesNotReadAccessibilityFocus() {
        let decision = FocusResolver.resolve(frontmost: "host", usesAccessibility: false,
            readApplication: { XCTFail(); return .missing }, readElement: { XCTFail(); return .missing },
            isPanel: { _ in false }, checkingPanel: false)
        guard case .confirmed("host") = decision else { return XCTFail() }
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
                events.map { AXNotification.windowCreated as AXNotification? }
                    .handleEvents(receiveCancel: { cancellations += 1 }).eraseToAnyPublisher()
            }
        ).sink { _ in
            updates += 1
            if updates == 1 { first.fulfill() }
            if updates > 2 { stale.fulfill() }
        }
        defer { token.cancel() }

        events.send(())
        await fulfillment(of: [first], timeout: 1)
        apps.send([])
        XCTAssertEqual(updates, 2, "Removing the focused process must refresh its host immediately")
        events.send(())
        await fulfillment(of: [stale], timeout: 0.2)
        XCTAssertEqual(cancellations, 1)
    }

    func testPersonalFloatingAppsAreObservedIndependentlyOfOrdinaryBrowsers() {
        let applications = CurrentValueSubject<[String], Never>([
            "com.eusoft.eudic", "com.eusoft.eudic.LightPeek", "com.apple.campo",
            "com.apple.Spotlight", "com.hezongyidev.Bob", "com.apple.Safari", "com.google.Chrome",
        ])
        var observed: [String] = []
        let token = ApplicationObservation.floatingWindowChanges(
            applications: applications.eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { app, notifications in
                observed.append(app)
                XCTAssertTrue(notifications.contains(.windowResized), "Missing early exit hint for \(app)")
                XCTAssertTrue(notifications.contains(.uiElementDestroyed))
                return Empty().eraseToAnyPublisher()
            }
        ).sink { _ in }
        defer { token.cancel() }

        XCTAssertEqual(observed, [
            "com.eusoft.eudic", "com.eusoft.eudic.LightPeek", "com.apple.campo", "com.apple.Spotlight", "com.hezongyidev.Bob",
        ])
    }

    func testReusedSpotlightPanelRefreshesOnFocusWithoutBeingCreatedAgain() async {
        let focus = PassthroughSubject<AXNotification, Never>()
        let refreshed = expectation(description: "reused panel focus is observed")
        let token = ApplicationObservation.floatingWindowChanges(
            applications: Just(["com.apple.campo"]).eraseToAnyPublisher(), bundleIdentifier: { $0 },
            observe: { _, notifications in
                focus.filter { notifications.contains($0) }.map(Optional.some).eraseToAnyPublisher()
            }
        ).first().sink { _ in refreshed.fulfill() }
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
                events.filter { notifications.contains($0) }.map(Optional.some).eraseToAnyPublisher()
            }
        ).sink { _ in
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
            currentApplication: { _, _ in "browser" },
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

    func testSameApplicationWorkspaceEventRefreshesWithoutReplacingHealthyObserver() {
        let events = PassthroughSubject<Void, Never>()
        let windowChanges = PassthroughSubject<String, Never>()
        var currentWindow = "first window"
        var values: [String?] = []
        var cancellations = 0
        let token = ApplicationObservation.updates(
            configurations: Just(true).eraseToAnyPublisher(),
            events: { _ in events.eraseToAnyPublisher() },
            currentApplication: { _, _ in "same browser process" },
            refreshExisting: { _ in windowChanges.send(currentWindow) },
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
        XCTAssertEqual(cancellations, 0)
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
            currentApplication: { _, _ in "browser" },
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
            currentApplication: { _, _ in current },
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
            currentApplication: { _, _ in current },
            observe: { app, _ in Just(app).eraseToAnyPublisher() }
        ).removeDuplicates().sink { observed.append($0) }
        defer { token.cancel() }

        current = nil
        events.send(())
        current = "app"
        events.send(())
        XCTAssertEqual(observed, ["app", nil, "app"])
    }

    private struct ContextSnapshot: Equatable {
        let url: String?
        let isComplete: Bool
    }

    private func deferredBrowserObservations(
        owner: ObservationResource,
        application: String = "browser",
        scheduler: RegistrationScheduler,
        attempt: @escaping () -> Bool,
        cancel: @escaping () -> Void
    ) -> AnyPublisher<(application: String, isInitial: Bool), Never> {
        AnyPublisher.create { [weak owner] observer in
            let initial = AXObservationInitialRefresh() {
                observer.send((application, true))
            }
            let connection = AXObservationRetry(schedule: scheduler.schedule) { [weak owner] in
                guard owner != nil else { return .unavailable }
                initial.start()
                guard attempt() else { return .retry }
                initial.didFinishRegistration(true)
                return .connected(cancel)
            }
            let startup = scheduler.schedule(after: 0) { connection.start() }
            return AnyCancellable {
                startup.cancel()
                initial.cancel()
                connection.cancel()
            }
        }
    }

    private final class RegistrationScheduler {
        private var action: (() -> Void)?

        var pendingAction: (() -> Void)? { action }

        func schedule(after _: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
            self.action = action
            return AnyCancellable { [weak self] in self?.action = nil }
        }

        func run() {
            let pending = action
            action = nil
            pending?()
        }
    }

    private final class ObservationResource {}

    private final class WeakObservationResource {
        weak var value: ObservationResource?
        init(_ value: ObservationResource) { self.value = value }
    }
}
