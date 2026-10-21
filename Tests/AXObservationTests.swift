import Combine
import XCTest
@testable import Input_Source_Pro

final class AXObservationTests: XCTestCase {
    private enum Failure: Error { case unsupported, removal }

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
