import Combine
import ApplicationServices
import AXSwift
import XCTest
@testable import Input_Source_Pro

final class AXObservationTests: XCTestCase {
    private enum Failure: Error { case unsupported, removal }

    func testReplacingAVerifiedWindowOnlyInvalidatesOnceForRepeatedEvents() {
        var window = 1
        var replacements = 0
        let session = AXObservationSession<Int>(windowReplaced: { replacements += 1 })
        session.start(registerApplication: { .connected() }, currentWindow: { window },
                      registerWindow: { _ in .connected() })
        defer { session.cancel() }
        session.refreshWindow()
        XCTAssertEqual(replacements, 0)
        window = 2
        session.refreshWindow()
        session.refreshWindow()
        XCTAssertEqual(replacements, 1)
    }

    func testCreatedWindowCanBeObservedButOnlyVerifiedFocusReplacesTheSession() {
        var focused: String? = "A"
        var watched: String?
        var replacements = 0
        let session = AXObservationSession<String>(windowReplaced: { replacements += 1 })
        session.start(registerApplication: { .connected() }, currentWindow: { focused }, registerWindow: { value in
            watched = value
            return .connected { watched = nil }
        })
        defer { session.cancel() }
        focused = nil
        session.refreshWindow(created: { "B" })
        XCTAssertEqual(watched, "B")
        XCTAssertEqual(replacements, 0)
        focused = "A"
        session.refreshWindow()
        XCTAssertEqual(watched, "A")
        XCTAssertEqual(replacements, 0)
        focused = nil
        session.refreshWindow(created: { "B" })
        focused = "B"
        session.refreshWindow()
        XCTAssertEqual(watched, "B")
        XCTAssertEqual(replacements, 1, "The fallback registration did not already verify B")
    }

    func testWindowIdentitySurvivesEmptyDiscoveryAndIsReleasedOnCancellation() {
        var replacements = 0
        var active = 0
        var current: WindowLifetimeProbe? = WindowLifetimeProbe(id: 1)
        weak let first = current
        let session = AXObservationSession<WindowLifetimeProbe>(windowReplaced: { replacements += 1 })
        session.start(registerApplication: { .connected() }, currentWindow: { current }, registerWindow: { _ in
            active += 1
            return .connected { active -= 1 }
        })
        current = nil
        session.refreshWindow()
        XCTAssertEqual(active, 0)
        XCTAssertNotNil(first)
        current = WindowLifetimeProbe(id: 1)
        session.refreshWindow()
        XCTAssertEqual(replacements, 0)
        XCTAssertEqual(active, 1)
        XCTAssertNil(first)
        current = nil
        session.refreshWindow()
        current = WindowLifetimeProbe(id: 2)
        weak let second = current
        session.refreshWindow()
        session.refreshWindow()
        XCTAssertEqual(replacements, 1)
        XCTAssertEqual(active, 1)
        current = nil
        session.refreshWindow()
        session.cancel()
        XCTAssertNil(second)
        XCTAssertEqual(active, 0)
    }

    func testWindowDiscoveryBackoffRecoversWithNoCallbackAndRetainsEstablishedWindow() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var unavailable = true
        var current = "first"
        var active: Set<String> = []
        var repaired = 0
        session.start(registerApplication: { .connected() }, currentWindow: {
            if unavailable { throw AXError.cannotComplete }
            return current
        }, registerWindow: { window in
            active.insert(window)
            return .connected { active.remove(window) }
        }, registrationDidFinish: {
            if $0.scope == .discovery && $0.isRegistered { repaired += 1 }
        })
        clock.advance(by: 2)
        unavailable = false
        clock.advance(by: 5)
        XCTAssertEqual(active, ["first"])
        current = "next"
        unavailable = true
        for _ in 0..<100 { session.refreshWindow() }
        XCTAssertEqual(active, ["first"])
        XCTAssertEqual(clock.scheduledCount, 1)
        unavailable = false
        clock.advance(by: 0.2)
        XCTAssertEqual(active, ["next"])
        XCTAssertEqual(repaired, 2)
        unavailable = true
        session.refreshWindow()
        session.cancel()
        XCTAssertTrue(active.isEmpty)
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testRepeatedWindowReplacementReleasesOldWindowsAndKeepsOneRegistration() {
        let session = AXObservationSession<WindowLifetimeProbe>()
        var currentWindow: WindowLifetimeProbe? = WindowLifetimeProbe(id: 0)
        weak let firstWindow = currentWindow
        var activeRegistrations = 0
        var maximumRegistrations = 0
        session.start(
            registerApplication: { .connected() }, currentWindow: { currentWindow },
            registerWindow: { window in
                activeRegistrations += 1
                maximumRegistrations = max(maximumRegistrations, activeRegistrations)
                return .connected {
                    withExtendedLifetime(window) { activeRegistrations -= 1 }
                }
            }
        )

        for id in 1...1_000 {
            currentWindow = WindowLifetimeProbe(id: id)
            session.updateWindow(currentWindow)
        }
        XCTAssertNil(firstWindow)
        XCTAssertEqual(activeRegistrations, 1)
        XCTAssertEqual(maximumRegistrations, 1)

        weak let lastWindow = currentWindow
        currentWindow = nil
        XCTAssertNotNil(lastWindow)
        session.cancel()
        XCTAssertNil(lastWindow)
        XCTAssertEqual(activeRegistrations, 0)
    }

    func testObserverCreationRetriesTransientFailureAndKeepsOneConnection() {
        let clock = RetryClock()
        var attempts = 0
        var cancellations = 0
        let connection = AXObservationRetry(schedule: clock.schedule) {
            attempts += 1
            if attempts == 1 { throw AXError.cannotComplete }
            return .connected { cancellations += 1 }
        }

        connection.start()
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(connection.isRegistered)
        clock.advance(by: 0.1)
        XCTAssertTrue(connection.isRegistered)
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 2)
        connection.cancel()
        connection.cancel()
        XCTAssertEqual(cancellations, 1)
    }

    func testCancellationInvalidatesAnAlreadyQueuedRetryCallback() {
        let clock = RetryClock()
        var attempts = 0
        let connection = AXObservationRetry(schedule: clock.schedule) {
            attempts += 1
            throw AXError.cannotComplete
        }
        connection.start()
        let queuedCallback = clock.lastCallback

        connection.cancel()
        queuedCallback?()
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testExhaustedRegistrationRecoversWithoutAnyCallback() {
        let clock = RetryClock()
        var attempts = 0
        var available = false
        let connection = AXObservationRetry(schedule: clock.schedule) {
            attempts += 1
            return available ? .connected() : .retry
        }
        connection.start()
        clock.advance(by: 2)
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(clock.scheduledCount, 1)

        available = true
        clock.advance(by: 5)
        XCTAssertTrue(connection.isRegistered)
        XCTAssertEqual(attempts, 5)
        clock.advance(by: 20)
        XCTAssertEqual(attempts, 5)
    }

    func testPersistentFailureHasOnlyOneTimerAndCancelsAfterHours() {
        let clock = RetryClock()
        var attempts = 0
        let connection = AXObservationRetry(schedule: clock.schedule) {
            attempts += 1
            return .retry
        }
        connection.start()
        clock.advance(by: 6 * 3600)
        XCTAssertEqual(attempts, 365)
        XCTAssertEqual(clock.scheduledCount, 1)
        connection.cancel()
        clock.advance(by: 3600)
        XCTAssertEqual(clock.scheduledCount, 0)
        XCTAssertEqual(attempts, 365)
    }

    func testRetryAddsOnlyMissingTransientNotificationsAndCleansEachOnce() {
        let clock = RetryClock()
        var attempts: [String] = []
        var removed: [String] = []
        var refreshes = 0
        let refresh = AXObservationInitialRefresh(earlySnapshot: false) { refreshes += 1 }
        refresh.start()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        session.start(registerApplication: {
            AXNotificationRegistrations.register(["working", "permanent", "missing"], add: { value in
                attempts.append(value)
                if value == "permanent" { throw AXError.notificationUnsupported }
                if value == "missing", attempts.count < 7 { throw AXError.cannotComplete }
            }, remove: { removed.append($0) })
        }, currentWindow: { nil }, registerWindow: { _ in .unavailable }, registrationDidFinish: refresh.didFinishRegistration)
        clock.advance(by: 2)
        XCTAssertTrue(removed.isEmpty)
        XCTAssertEqual(attempts.count, 6)
        clock.advance(by: 500)
        XCTAssertEqual(attempts, ["working", "permanent"] + Array(repeating: "missing", count: 5))
        XCTAssertGreaterThanOrEqual(refreshes, 2)
        XCTAssertEqual(clock.scheduledCount, 0)
        session.cancel()
        XCTAssertEqual(removed, ["working", "missing"])
    }

    func testSameWindowRecoversAfterItsFirstRegistrationFails() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var activeRegistrations = 0
        session.start(
            registerApplication: { .connected() }, currentWindow: { "same-window" },
            registerWindow: { _ in
                attempts += 1
                if attempts == 1 { throw AXError.cannotComplete }
                activeRegistrations += 1
                return .connected { activeRegistrations -= 1 }
            }
        )
        XCTAssertFalse(session.hasWindow, "Finding a window is not proof its notifications were registered")
        clock.advance(by: 0.1)
        XCTAssertTrue(session.hasWindow)
        session.updateWindow("same-window")
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(activeRegistrations, 1)
        session.cancel()
        XCTAssertEqual(activeRegistrations, 0)
    }

    func testReplacingWindowCancelsItsFailedRegistrationRetry() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts: [String] = []
        session.start(
            registerApplication: { .connected() }, currentWindow: { "old" },
            registerWindow: { window in
                attempts.append(window)
                return window == "old" ? .retry : .connected()
            }
        )
        let oldCallback = clock.lastCallback
        session.updateWindow("new")
        oldCallback?()
        clock.advance(by: 10)
        XCTAssertEqual(attempts, ["old", "new"])
        XCTAssertTrue(session.hasWindow)
    }

    func testApplicationRegistrationRecoveryUsesFreshWindowAndEmitsInitialOnce() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var appAttempts = 0
        var currentWindow = "old"
        var activeWindows = Set<String>()
        var refreshes = 0
        session.start(
            registerApplication: {
                appAttempts += 1
                if appAttempts == 1 { throw AXError.cannotComplete }
                return .connected()
            },
            currentWindow: { currentWindow },
            registerWindow: { window in
                activeWindows.insert(window)
                return .connected { activeWindows.remove(window) }
            },
            registrationDidFinish: { if $0.scope == .application && $0.isRegistered { refreshes += 1 } }
        )
        currentWindow = "new"
        clock.advance(by: 10)
        XCTAssertEqual(activeWindows, ["new"])
        XCTAssertEqual(refreshes, 1)
        session.cancel()
        XCTAssertTrue(activeWindows.isEmpty)
    }

    func testPartialApplicationRegistrationRefreshesPageWhenMissingNotificationRecovers() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var page = "page-a"
        var snapshots: [String] = []
        let initial = AXObservationInitialRefresh() { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                return AXNotificationRegistrations.register(["focus", "title"], add: {
                    if $0 == "title" { attempts += 1 }
                    if $0 == "title", attempts == 1 { throw AXError.cannotComplete }
                }, remove: { _ in })
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
        )
        XCTAssertEqual(snapshots, ["page-a", "page-a"])

        // Navigation happened while its notification was missing, so no real
        // event is available to repair the resolved but now stale snapshot.
        page = "page-b"
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b"])
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(snapshots.count, 3)
    }

    func testPartialRetryRefreshesWhenRecoveredNotificationSetChanges() {
        for observesWindow in [false, true] {
            let clock = RetryClock()
            let session = AXObservationSession<String>(schedule: clock.schedule)
            var attempts = 0
            var page = "page-a"
            var snapshots: [String] = []
            let initial = AXObservationInitialRefresh() { snapshots.append(page) }
            defer { initial.cancel(); session.cancel() }
            func registerPartial() -> AXObservationRegistration {
                return AXNotificationRegistrations.register(["focus", "title", "window"], add: { notification in
                    if notification == "title" { attempts += 1 }
                    // The recovered title notification can have missed a page
                    // change even though a different notification still fails.
                    if notification == "window" || (notification == "title" && attempts == 1) {
                        throw AXError.cannotComplete
                    }
                }, remove: { _ in })
            }

            initial.start()
            session.start(
                registerApplication: { observesWindow ? .connected() : registerPartial() },
                currentWindow: { observesWindow ? "window" : nil },
                registerWindow: { _ in registerPartial() }, registrationDidFinish: initial.didFinishRegistration
            )
            snapshots.removeAll()

            page = "page-b"
            clock.advance(by: 0.1)

            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(snapshots, ["page-b"],
                           "A usable retry must repair missed events even when the result remains partial")
        }
    }

    func testFirstUsableFallbackWindowRefreshesWhenApplicationRegistrationIsUnavailable() {
        for isPartial in [false, true] {
            let clock = RetryClock()
            let session = AXObservationSession<String>(schedule: clock.schedule)
            var page = "page-a"
            var snapshots: [String] = []
            let initial = AXObservationInitialRefresh() { snapshots.append(page) }
            defer { initial.cancel(); session.cancel() }

            initial.start()
            session.start(
                registerApplication: {
                    page = "page-b"
                    return .unavailable
                },
                currentWindow: { "window" },
                registerWindow: { _ in
                    AXObservationRegistration(token: AnyCancellable {}, needsRetry: isPartial)
                }, registrationDidFinish: initial.didFinishRegistration
            )

            XCTAssertTrue(session.hasWindow)
            XCTAssertEqual(snapshots, ["page-a", "page-b"],
                           "The first usable fallback window must close the gap when the application cannot")
        }
    }

    func testUnavailableApplicationRegistrationRefreshesAsSoonAsPartialObservationRecovers() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var page = "page-a"
        var snapshots: [String] = []
        let initial = AXObservationInitialRefresh() { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                attempts += 1
                if attempts == 1 { return .retry }
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: attempts < 4)
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
        )
        page = "page-b"
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, ["page-a", "page-b"], "Some usable observations must restore the immediate recovery read")

        page = "page-c"
        clock.advance(by: 0.3)
        XCTAssertEqual(snapshots, ["page-a", "page-b", "page-c"],
                       "Every usable recovery repairs missed notification gaps")

        page = "page-d"
        clock.advance(by: 0.8)
        XCTAssertEqual(snapshots, ["page-a", "page-b", "page-c", "page-d"])
        XCTAssertEqual(attempts, 4)
    }

    func testUnavailableWindowRegistrationRefreshesAsSoonAsPartialObservationRecovers() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var page = "page-a"
        var snapshots: [String] = []
        let initial = AXObservationInitialRefresh() { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in
                attempts += 1
                if attempts == 1 { throw AXError.cannotComplete }
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: attempts < 4)
            }, registrationDidFinish: initial.didFinishRegistration
        )
        page = "page-b"
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b"])

        page = "page-c"
        clock.advance(by: 0.3)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b", "page-c"])

        page = "page-d"
        clock.advance(by: 0.8)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b", "page-c", "page-d"])
        XCTAssertEqual(attempts, 4)
    }

    func testWindowRegistrationRecoveryRefreshesPageAfterPartialOrThrownFailure() {
        for throwsFailure in [false, true] {
            let clock = RetryClock()
            let session = AXObservationSession<String>(schedule: clock.schedule)
            var attempts = 0
            var page = "page-a"
            var snapshots: [String] = []
            let initial = AXObservationInitialRefresh() { snapshots.append(page) }
            defer { initial.cancel(); session.cancel() }
            initial.start()
            session.start(
                registerApplication: { .connected() }, currentWindow: { "window" },
                registerWindow: { _ in
                    if throwsFailure, attempts == 0 {
                        attempts += 1
                        throw AXError.cannotComplete
                    }
                    return AXNotificationRegistrations.register(["focus", "title"], add: {
                        if $0 == "title" { attempts += 1 }
                        if $0 == "title", attempts == 1 { throw AXError.cannotComplete }
                    }, remove: { _ in })
                }, registrationDidFinish: initial.didFinishRegistration
            )
            XCTAssertEqual(snapshots, ["page-a", "page-a"])

            page = "page-b"
            clock.advance(by: 0.1)
            XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b"])
            clock.advance(by: 10)
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(snapshots.count, 3)
        }
    }

    func testApplicationRecoveryDoesNotDiscardIndependentWindowRecovery() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var appAttempts = 0
        var windowAttempts = 0
        var page = "page-a"
        var snapshots: [String] = []
        let initial = AXObservationInitialRefresh() { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                appAttempts += 1
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: appAttempts == 1)
            },
            currentWindow: { "window" },
            registerWindow: { _ in
                windowAttempts += 1
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: windowAttempts < 3)
            }, registrationDidFinish: initial.didFinishRegistration
        )
        page = "page-b"
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b", "page-b"])

        page = "page-c"
        clock.advance(by: 0.3)
        XCTAssertEqual(snapshots, ["page-a", "page-a", "page-b", "page-b", "page-c"])
        XCTAssertEqual(appAttempts, 2)
        XCTAssertEqual(windowAttempts, 3)
    }

    func testCompleteInitialApplicationAndWindowRegistrationShareOneFollowupSnapshot() {
        let session = AXObservationSession<String>()
        var snapshots = 0
        let initial = AXObservationInitialRefresh() { snapshots += 1 }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in .connected() },
            registrationDidFinish: initial.didFinishRegistration
        )
        session.updateWindow("replacement")
        XCTAssertEqual(snapshots, 2)
    }

    func testPartialRegistrationStillRefreshesUnresolvedInitialPageImmediately() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var page: String?
        var snapshots: [String?] = []
        let initial = AXObservationInitialRefresh() {
            snapshots.append(page)
        }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                attempts += 1
                page = "page-a"
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: attempts == 1)
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() }, registrationDidFinish: initial.didFinishRegistration
        )

        XCTAssertEqual(snapshots, [nil, "page-a"], "Do not wait for retry to repair the unresolved initial page")
        XCTAssertEqual(attempts, 1)
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, [nil, "page-a", "page-a"])
        XCTAssertEqual(attempts, 2)
    }

    func testCancelledWindowRecoveryCannotPublishAStaleSnapshot() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var snapshots = 0
        var attempts = 0
        let initial = AXObservationInitialRefresh() { snapshots += 1 }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in
                attempts += 1
                return attempts == 1 ? .retry : .connected()
            }, registrationDidFinish: initial.didFinishRegistration
        )
        let pendingRecovery = clock.lastCallback
        initial.cancel()
        session.cancel()
        pendingRecovery?()
        clock.advance(by: 10)
        initial.didFinishRegistration(true)

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(snapshots, 2)
    }

    func testFloatingObservationChecksFocusAtRegistrationAndAfterPartialRecovery() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var appAttempts = 0
        var windowAttempts = 0
        var snapshotCount = 0
        let initial = AXObservationInitialRefresh(earlySnapshot: false) { snapshotCount += 1 }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                appAttempts += 1
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: appAttempts == 1)
            },
            currentWindow: { "window" },
            registerWindow: { _ in
                windowAttempts += 1
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: windowAttempts == 1)
            },
            registrationDidFinish: initial.didFinishRegistration
        )
        clock.advance(by: 10)

        XCTAssertEqual(appAttempts, 2)
        XCTAssertEqual(windowAttempts, 2)
        XCTAssertEqual(snapshotCount, 3)
    }

    func testFloatingRegistrationRecoveryChecksFocusOnce() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var refreshes = 0
        session.start(
            registerApplication: {
                attempts += 1
                return attempts == 1 ? .retry : .connected()
            }, currentWindow: { nil }, registerWindow: { _ in .connected() },
            registrationDidFinish: { if $0.scope == .application && $0.isRegistered { refreshes += 1 } }
        )
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(refreshes, 1)
    }

    func testUnsupportedNotificationKeepsSupportedRegistrationWithoutRetrying() {
        let clock = RetryClock()
        var added: [String] = []
        var removed: [String] = []
        let connection = AXObservationRetry(schedule: clock.schedule) {
            AXNotificationRegistrations.register(["unsupported", "focus"], add: {
                added.append($0)
                if $0 == "unsupported" { throw AXError.notificationUnsupported }
            }, remove: { removed.append($0) })
        }
        connection.start()
        clock.advance(by: 10)
        XCTAssertTrue(connection.isRegistered)
        XCTAssertEqual(added, ["unsupported", "focus"])
        connection.cancel()
        XCTAssertEqual(removed, ["focus"])
    }

    func testInitialRefreshRunsAfterApplicationAndExistingWindowRegistration() {
        let session = AXObservationSession<String>()
        var events: [String] = []
        session.start(
            registerApplication: { events.append("application"); return .connected() },
            currentWindow: { "existing" },
            registerWindow: { events.append("window:\($0)"); return .connected() },
            registrationDidFinish: { if $0.scope == .application && $0.isRegistered { events.append("refresh") } }
        )

        XCTAssertEqual(events, ["application", "window:existing", "refresh"])
        session.cancel()
    }

    func testFloatingApplicationRegistrationDoesNotGenerateRefreshLoop() {
        let session = AXObservationSession<String>()
        var refreshes = 0
        session.start(
            registerApplication: { .connected() }, currentWindow: { nil },
            registerWindow: { _ in .connected() }, registrationDidFinish: { if $0.scope == .application && $0.isRegistered { refreshes += 1 } }
        )

        XCTAssertEqual(refreshes, 1)
        session.cancel()
    }

    func testWindowChangesCancelOldTokenBeforeRegisteringReplacement() {
        let session = AXObservationSession<String>()
        var events: [String] = []
        session.start(
            registerApplication: { .connected { events.append("remove:application") } },
            currentWindow: { "first" },
            registerWindow: { window in
                events.append("add:\(window)")
                return .connected { events.append("remove:\(window)") }
            }
        )

        session.updateWindow("first")
        session.updateWindow("second")
        session.cancel()
        session.cancel()
        session.updateWindow("after-cancellation")

        XCTAssertEqual(events, [
            "add:first", "remove:first", "add:second", "remove:second", "remove:application"
        ])
        XCTAssertFalse(session.hasWindow)
    }

    func testMissingWindowCanRecoverAndLoseFocusWithoutAccumulatingTokens() {
        let session = AXObservationSession<String>()
        var activeWindows = Set<String>()
        var maximumActive = 0
        var refreshes = 0
        session.start(
            registerApplication: { .connected() }, currentWindow: { nil },
            registerWindow: { window in
                activeWindows.insert(window)
                maximumActive = max(maximumActive, activeWindows.count)
                return .connected { activeWindows.remove(window) }
            },
            registrationDidFinish: { if $0.scope == .application && $0.isRegistered { refreshes += 1 } }
        )

        XCTAssertEqual(refreshes, 1)
        XCTAssertFalse(session.hasWindow)
        session.updateWindow("first")
        XCTAssertTrue(session.hasWindow)
        session.updateWindow(nil)
        XCTAssertTrue(activeWindows.isEmpty)
        session.updateWindow("second")
        XCTAssertEqual(activeWindows, ["second"])
        XCTAssertEqual(maximumActive, 1)
        session.cancel()
        XCTAssertTrue(activeWindows.isEmpty)
    }

    func testDroppingSessionCancelsApplicationAndWindowRegistrations() {
        var removals = 0
        var session: AXObservationSession<String>? = AXObservationSession()
        session?.start(
            registerApplication: { .connected { removals += 1 } }, currentWindow: { "window" },
            registerWindow: { _ in .connected { removals += 1 } }
        )
        session = nil

        XCTAssertEqual(removals, 2)
    }

    func testUnsupportedNotificationDoesNotSkipLaterRegistrations() {
        var added: [String] = []
        var removed: [String] = []
        let token = AXNotificationRegistrations.register(
            ["focus", "unsupported", "title", "focus"],
            add: {
                added.append($0)
                if $0 == "unsupported" { throw Failure.unsupported }
            },
            remove: { removed.append($0) }
        )
        XCTAssertEqual(added, ["focus", "unsupported", "title"])
        token.cancel()
        token.cancel()
        XCTAssertEqual(removed, ["focus", "title"])
    }

    func testCleanupContinuesAfterOneRemovalFailure() {
        var removed: [String] = []
        let token = AXNotificationRegistrations.register(
            [1, 2, 3], add: { _ in },
            remove: {
                removed.append(String($0))
                if $0 == 1 { throw Failure.removal }
            }
        )
        token.cancel()
        XCTAssertEqual(removed, ["1", "2", "3"])
    }

    private final class WindowLifetimeProbe: Equatable {
        let id: Int
        init(id: Int) { self.id = id }
        static func == (lhs: WindowLifetimeProbe, rhs: WindowLifetimeProbe) -> Bool { lhs.id == rhs.id }
    }

    private final class RetryClock {
        private struct Work {
            let deadline: TimeInterval
            let action: () -> Void
        }
        private var now: TimeInterval = 0
        private var nextID = 0
        private var work: [Int: Work] = [:]
        private(set) var lastCallback: (() -> Void)?
        var scheduledCount: Int { work.count }

        func schedule(after delay: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
            nextID += 1
            let id = nextID
            work[id] = Work(deadline: now + delay, action: action)
            lastCallback = action
            return AnyCancellable { [weak self] in self?.work.removeValue(forKey: id) }
        }

        func advance(by duration: TimeInterval) {
            let end = now + duration
            while let next = work.min(by: { $0.value.deadline < $1.value.deadline }), next.value.deadline <= end {
                work.removeValue(forKey: next.key)
                now = next.value.deadline
                next.value.action()
            }
            now = end
        }
    }
}
