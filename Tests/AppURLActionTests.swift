import XCTest
@testable import Input_Source_Pro

final class AppURLActionTests: XCTestCase {
    func testPendingURLQueueBoundsFloodAndPreservesFIFO() {
        var queue = PendingURLRequests()
        let urls = (0..<1_000).map { URL(fileURLWithPath: "/tmp/import-\($0).json") }
        for (index, url) in urls.enumerated() {
            XCTAssertEqual(queue.append(url), index < 16 ? .queued : .rejected)
        }
        var received: [URL] = []
        while let url = queue.popFirst() { received.append(url) }
        XCTAssertEqual(received, Array(urls.prefix(16)))
        XCTAssertTrue(queue.finishDrain())
        XCTAssertFalse(queue.finishDrain())
        XCTAssertEqual(queue.append(urls[0]), .queued)
    }

    func testPendingURLQueueDeduplicatesOnlyPendingRequests() {
        var queue = PendingURLRequests()
        let url = URL(fileURLWithPath: "/tmp/import.json")
        XCTAssertEqual(queue.append(url), .queued)
        for _ in 0..<1_000 { XCTAssertEqual(queue.append(url), .duplicate) }
        XCTAssertEqual(queue.popFirst(), url)
        XCTAssertNil(queue.popFirst())
        XCTAssertFalse(queue.finishDrain())
        XCTAssertEqual(queue.append(url), .queued)
    }

    func testPendingURLQueueRejectsOversizedRequestsBeforeRetainingThem() {
        var queue = PendingURLRequests()
        let url = URL(string: "inputflow://import?path=/" + String(repeating: "a", count: 16_384))!
        XCTAssertEqual(queue.append(url), .rejected)
        XCTAssertTrue(queue.isEmpty)
        XCTAssertTrue(queue.finishDrain())
    }

    func testFinishingDrainDiscardsExcessWorkAndResetsAdmission() {
        var queue = PendingURLRequests()
        let url = URL(fileURLWithPath: "/tmp/import.json")
        queue.append(url)
        XCTAssertTrue(queue.finishDrain())
        XCTAssertTrue(queue.isEmpty)
        XCTAssertEqual(queue.append(url), .queued)
        XCTAssertEqual(queue.popFirst(), url)
        XCTAssertFalse(queue.finishDrain())
    }

    private func action(_ string: String) -> AppURLAction {
        guard let url = URL(string: string) else {
            XCTFail("Invalid test URL: \(string)")
            return .unsupported
        }
        return AppURLAction(url: url)
    }

    func testHostFormImportWithPath() {
        XCTAssertEqual(
            action("inputflow://import?path=/tmp/settings.json"),
            .importSettings(fileURL: URL(fileURLWithPath: "/tmp/settings.json"))
        )
    }

    func testSchemeAndActionAreCaseInsensitive() {
        XCTAssertEqual(
            action("InputFlow://IMPORT?path=/tmp/settings.json"),
            .importSettings(fileURL: URL(fileURLWithPath: "/tmp/settings.json"))
        )
    }

    func testPercentEncodedPathIsDecodedOnce() {
        guard case let .importSettings(fileURL) =
            action("inputflow://import?path=/tmp/my%20config.json")
        else {
            return XCTFail("Expected importSettings")
        }
        XCTAssertEqual(fileURL.path, "/tmp/my config.json")
    }

    func testTildeIsExpanded() {
        guard case let .importSettings(fileURL) =
            action("inputflow://import?path=~/settings.json")
        else {
            return XCTFail("Expected importSettings")
        }
        XCTAssertFalse(fileURL.path.contains("~"))
        XCTAssertEqual(fileURL.path, NSHomeDirectory() + "/settings.json")
    }

    func testMissingPathQueryItem() {
        XCTAssertEqual(action("inputflow://import"), .importInvalidPath)
    }

    func testEmptyPathQueryItem() {
        XCTAssertEqual(action("inputflow://import?path="), .importInvalidPath)
    }

    func testRelativePathIsRejected() {
        // A GUI app launched via `open` runs with CWD `/`, so a relative path
        // could never resolve to what the caller meant — reject it outright.
        XCTAssertEqual(action("inputflow://import?path=settings.json"), .importInvalidPath)
        XCTAssertEqual(action("inputflow://import?path=./settings.json"), .importInvalidPath)
    }

    func testUnsupportedImportSpellingsDoNotActivateTheApplication() {
        for variant in ["inputflow:import", "inputflow:///import", "inputflow://import/extra",
                        "inputflow://user@import", "inputflow://import:80"] {
            XCTAssertEqual(action(variant + "?path=/tmp/settings.json"), .unsupported)
        }
    }

    func testDuplicateAndEmbeddedNullPathsAreInvalid() {
        XCTAssertEqual(action("inputflow://import?path=/tmp/a&path=/tmp/b"), .importInvalidPath)
        XCTAssertEqual(action("inputflow://import?path=/tmp/a%00b"), .importInvalidPath)
    }

    func testQueryOptionsCannotBypassConfirmation() {
        for value in ["1", "TRUE", "0", "yes", "false", ""] {
            XCTAssertEqual(
                action("inputflow://import?path=/tmp/settings.json&silent=\(value)"),
                .importSettings(fileURL: URL(fileURLWithPath: "/tmp/settings.json"))
            )
        }
    }

    func testUnknownActionIsUnsupported() {
        XCTAssertEqual(action("inputflow://export?path=/tmp/settings.json"), .unsupported)
    }

    func testForeignSchemeIsUnsupported() {
        XCTAssertEqual(action("https://import?path=/tmp/settings.json"), .unsupported)
    }
}
