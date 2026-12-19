import Combine
import ApplicationServices
import AXSwift
import XCTest
@testable import Input_Source_Pro

final class AXObservationTests: XCTestCase {
    private enum Failure: Error { case unsupported, removal }

    func testRepeatedWindowReplacementReleasesOldWindowsAndKeepsOneRegistration() {
        let session = AXObservationSession<WindowLifetimeProbe>()
        var currentWindow: WindowLifetimeProbe? = WindowLifetimeProbe(id: 0)
        weak var firstWindow = currentWindow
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
            },
            emitInitial: false, emit: {}
        )

        for id in 1...1_000 {
            currentWindow = WindowLifetimeProbe(id: id)
            session.updateWindow(currentWindow)
        }
        XCTAssertNil(firstWindow)
        XCTAssertEqual(activeRegistrations, 1)
        XCTAssertEqual(maximumRegistrations, 1)

        weak var lastWindow = currentWindow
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
        connection.retryAfterEvent()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(clock.scheduledCount, 0)
    }

    func testRetryBudgetStopsAndLaterRealEventCanRecover() {
        let clock = RetryClock()
        var attempts = 0
        var available = false
        let connection = AXObservationRetry(schedule: clock.schedule) {
            attempts += 1
            return available ? .connected() : .retry
        }
        connection.start()
        clock.advance(by: 20)
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(clock.scheduledCount, 0)

        available = true
        connection.retryAfterEvent()
        XCTAssertTrue(connection.isRegistered)
        XCTAssertEqual(attempts, 5)
        clock.advance(by: 20)
        XCTAssertEqual(attempts, 5)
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
            },
            emitInitial: false, emit: { XCTFail("Floating observation must not synthesize focus") }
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
            },
            emitInitial: false, emit: {}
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
            emitInitial: true, emit: { refreshes += 1 }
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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                attempts += 1
                return AXNotificationRegistrations.register(["focus", "title"], add: {
                    if $0 == "title", attempts == 1 { throw AXError.cannotComplete }
                }, remove: { _ in })
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
            let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
            defer { initial.cancel(); session.cancel() }
            func registerPartial() -> AXObservationRegistration {
                attempts += 1
                return AXNotificationRegistrations.register(["focus", "title"], add: { notification in
                    // The recovered title notification can have missed a page
                    // change even though a different notification still fails.
                    if notification == (attempts == 1 ? "title" : "focus") {
                        throw AXError.cannotComplete
                    }
                }, remove: { _ in })
            }

            initial.start()
            session.start(
                registerApplication: { observesWindow ? .connected() : registerPartial() },
                currentWindow: { observesWindow ? "window" : nil },
                registerWindow: { _ in registerPartial() },
                emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
            let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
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
                },
                emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: {
                attempts += 1
                if attempts == 1 { return .retry }
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: attempts < 4)
            },
            currentWindow: { nil }, registerWindow: { _ in .connected() },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
        )
        page = "page-b"
        clock.advance(by: 0.1)
        XCTAssertEqual(snapshots, ["page-a", "page-b"], "Some usable observations must restore the immediate recovery read")

        page = "page-c"
        clock.advance(by: 0.3)
        XCTAssertEqual(snapshots, ["page-a", "page-b", "page-c"],
                       "Every usable retry repairs the gap created by replacing its previous registrations")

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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in
                attempts += 1
                if attempts == 1 { throw AXError.cannotComplete }
                return AXObservationRegistration(token: AnyCancellable {}, needsRetry: attempts < 4)
            },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
            let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
            defer { initial.cancel(); session.cancel() }
            initial.start()
            session.start(
                registerApplication: { .connected() }, currentWindow: { "window" },
                registerWindow: { _ in
                    attempts += 1
                    if throwsFailure, attempts == 1 { throw AXError.cannotComplete }
                    return AXNotificationRegistrations.register(["focus", "title"], add: {
                        if $0 == "title", attempts == 1 { throw AXError.cannotComplete }
                    }, remove: { _ in })
                },
                emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots.append(page) }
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
            },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots += 1 }
        defer { initial.cancel(); session.cancel() }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in .connected() }, emitInitial: false, emit: {},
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
        let initial = AXObservationInitialRefresh(isEnabled: true) {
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
            currentWindow: { nil }, registerWindow: { _ in .connected() },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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
        let initial = AXObservationInitialRefresh(isEnabled: true) { snapshots += 1 }
        initial.start()
        session.start(
            registerApplication: { .connected() }, currentWindow: { "window" },
            registerWindow: { _ in
                attempts += 1
                return attempts == 1 ? .retry : .connected()
            },
            emitInitial: false, emit: {}, registrationDidFinish: initial.didFinishRegistration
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

    func testFloatingObservationDoesNotPublishSyntheticSnapshotsAfterPartialRecovery() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var appAttempts = 0
        var windowAttempts = 0
        let initial = AXObservationInitialRefresh(isEnabled: false) {
            XCTFail("Floating observations must be driven by real focus events")
        }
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
            emitInitial: false, emit: { XCTFail("No synthetic session event") },
            registrationDidFinish: initial.didFinishRegistration
        )
        clock.advance(by: 10)

        XCTAssertEqual(appAttempts, 2)
        XCTAssertEqual(windowAttempts, 2)
    }

    func testFloatingRegistrationRecoveryDoesNotSynthesizeFocusEvents() {
        let clock = RetryClock()
        let session = AXObservationSession<String>(schedule: clock.schedule)
        var attempts = 0
        var refreshes = 0
        session.start(
            registerApplication: {
                attempts += 1
                return attempts == 1 ? .retry : .connected()
            }, currentWindow: { nil }, registerWindow: { _ in .connected() },
            emitInitial: false, emit: { refreshes += 1 }
        )
        clock.advance(by: 10)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(refreshes, 0)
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
            emitInitial: true,
            emit: { events.append("refresh") }
        )

        XCTAssertEqual(events, ["application", "window:existing", "refresh"])
        session.cancel()
    }

    func testFloatingApplicationRegistrationDoesNotGenerateRefreshLoop() {
        let session = AXObservationSession<String>()
        var refreshes = 0
        session.start(
            registerApplication: { .connected() }, currentWindow: { nil },
            registerWindow: { _ in .connected() }, emitInitial: false,
            emit: { refreshes += 1 }
        )

        XCTAssertEqual(refreshes, 0)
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
            },
            emitInitial: false, emit: {}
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
            emitInitial: true, emit: { refreshes += 1 }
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
            registerWindow: { _ in .connected { removals += 1 } }, emitInitial: false, emit: {}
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
