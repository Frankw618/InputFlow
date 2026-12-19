import Combine
import XCTest
@testable import Input_Source_Pro

final class AXObservationTests: XCTestCase {
    private enum Failure: Error { case unsupported, removal }

    func testInitialRefreshRunsAfterApplicationAndExistingWindowRegistration() {
        let session = AXObservationSession<String>()
        var events: [String] = []
        session.start(
            registerApplication: { events.append("application"); return AnyCancellable {} },
            currentWindow: { "existing" },
            registerWindow: { events.append("window:\($0)"); return AnyCancellable {} },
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
            registerApplication: { AnyCancellable {} }, currentWindow: { nil },
            registerWindow: { _ in AnyCancellable {} }, emitInitial: false,
            emit: { refreshes += 1 }
        )

        XCTAssertEqual(refreshes, 0)
        session.cancel()
    }

    func testWindowChangesCancelOldTokenBeforeRegisteringReplacement() {
        let session = AXObservationSession<String>()
        var events: [String] = []
        session.start(
            registerApplication: { AnyCancellable { events.append("remove:application") } },
            currentWindow: { "first" },
            registerWindow: { window in
                events.append("add:\(window)")
                return AnyCancellable { events.append("remove:\(window)") }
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
            registerApplication: { AnyCancellable {} }, currentWindow: { nil },
            registerWindow: { window in
                activeWindows.insert(window)
                maximumActive = max(maximumActive, activeWindows.count)
                return AnyCancellable { activeWindows.remove(window) }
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
            registerApplication: { AnyCancellable { removals += 1 } }, currentWindow: { "window" },
            registerWindow: { _ in AnyCancellable { removals += 1 } }, emitInitial: false, emit: {}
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
}
