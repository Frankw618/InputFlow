import XCTest
@testable import Input_Source_Pro

final class TestHarnessTests: XCTestCase {
    func testCanLoadApplicationModule() {
        XCTAssertEqual(BrowserRuleType.domain.name, "DOMAIN")
    }

    func testHostedTestsCannotEnableProductionDiagnostics() {
        XCTAssertTrue(AppDelegate.isRunningTests)
        XCTAssertFalse(InputSourceDiagnostics.isEnabled)
    }
}

final class DiagnosticLoggingTests: XCTestCase {
    func testLogRotationNeverDeletesDirectoriesOrFollowsOtherFiles() throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: dir) }
        let files = DiagnosticLogFiles(directory: dir)
        let handle = try files.openCurrent()
        try handle.write(contentsOf: Data("demo".utf8))
        try handle.close()
        let current = dir.appendingPathComponent("input-source.log")
        let prior = dir.appendingPathComponent("input-source-previous.log")
        try manager.createDirectory(at: prior, withIntermediateDirectories: false)
        XCTAssertThrowsError(try files.rotate())
        XCTAssertTrue(manager.fileExists(atPath: prior.path))
        try manager.removeItem(at: prior)
        try files.rotate()
        try manager.createSymbolicLink(at: current, withDestinationURL: prior)
        XCTAssertThrowsError(try files.openCurrent())
        try manager.removeItem(at: current)
        try manager.linkItem(at: prior, to: current)
        XCTAssertThrowsError(try files.openCurrent())
        XCTAssertEqual(try Data(contentsOf: prior), Data("demo".utf8))
    }

    func testBlockedSinkKeepsOneScheduledDrainAndBoundedPendingBytes() {
        var scheduled: [@Sendable () -> Void] = []
        var written: [String] = []
        let writer = BoundedDiagnosticWriter(
            capacity: 4, maximumRecordBytes: 128,
            schedule: { scheduled.append($0) },
            write: { written.append(String(decoding: $0, as: UTF8.self)) },
            onFailure: { XCTFail("Unexpected failure: \($0)") }
        )
        for index in 0..<1000 { writer.enqueue("record-\(index)") }

        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(writer.state.pendingCount, 4)
        XCTAssertLessThanOrEqual(writer.state.pendingBytes, 4 * 128)
        XCTAssertEqual(writer.state.totalDropped, 996)
        scheduled.removeFirst()()
        XCTAssertEqual(written.first, "DIAGNOSTICS dropped=996 reason=buffer-full\n")
        XCTAssertEqual(Array(written.dropFirst()), (0..<4).map { "record-\($0)\n" })
        XCTAssertEqual(writer.state.pendingCount, 0)
        XCTAssertEqual(writer.state.pendingBytes, 0)
        XCTAssertFalse(writer.state.isDraining)
    }

    func testRecordTruncationIsBoundedAndPreservesUTF8() throws {
        var scheduled: [@Sendable () -> Void] = []
        var written: [Data] = []
        let writer = BoundedDiagnosticWriter(
            capacity: 2, maximumRecordBytes: 32,
            schedule: { scheduled.append($0) }, write: { written.append($0) },
            onFailure: { XCTFail("Unexpected failure: \($0)") }
        )
        writer.enqueue(String(repeating: "🙂", count: 1000))
        scheduled.removeFirst()()
        let data = try XCTUnwrap(written.first)
        XCTAssertLessThanOrEqual(data.count, 32)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.hasSuffix(" [truncated]\n"))
    }

    func testConcurrentProducersStillScheduleOneDrainAndRespectCapacity() throws {
        let schedulerLock = NSLock()
        var scheduleCount = 0
        var drain: (@Sendable () -> Void)?
        let writer = BoundedDiagnosticWriter(
            capacity: 8, maximumRecordBytes: 64,
            schedule: { work in
                schedulerLock.lock()
                scheduleCount += 1
                drain = work
                schedulerLock.unlock()
            },
            write: { _ in }, onFailure: { XCTFail("Unexpected failure: \($0)") }
        )
        DispatchQueue.concurrentPerform(iterations: 1000) { writer.enqueue("record-\($0)") }
        let state = writer.state
        XCTAssertEqual(scheduleCount, 1)
        XCTAssertEqual(state.pendingCount, 8)
        XCTAssertEqual(state.pendingCount + state.totalDropped, 1000)
        XCTAssertLessThanOrEqual(state.pendingBytes, 8 * 64)
        try XCTUnwrap(drain)()
        XCTAssertEqual(writer.state.pendingCount, 0)
        XCTAssertFalse(writer.state.isDraining)
    }

    func testWriteFailureClearsPendingRecordsClosesSinkAndStopsScheduling() {
        var scheduled: [@Sendable () -> Void] = []
        var writes = 0
        var closeCalls = 0
        let writer = BoundedDiagnosticWriter(
            capacity: 4, maximumRecordBytes: 32,
            schedule: { scheduled.append($0) },
            write: { _ in writes += 1; throw CocoaError(.fileWriteUnknown) },
            onFailure: { _ in closeCalls += 1 }
        )
        for index in 0..<4 { writer.enqueue("before-\(index)") }
        scheduled.removeFirst()()
        for index in 0..<1000 { writer.enqueue("after-\(index)") }

        XCTAssertEqual(writes, 1)
        XCTAssertEqual(closeCalls, 1)
        XCTAssertTrue(writer.state.isStopped)
        XCTAssertFalse(writer.state.isDraining)
        XCTAssertEqual(writer.state.pendingCount, 0)
        XCTAssertEqual(writer.state.pendingBytes, 0)
        XCTAssertTrue(scheduled.isEmpty)
    }

    func testEnqueueDuringDrainUsesTheSameDrainAndPreservesFIFO() {
        var scheduled: [@Sendable () -> Void] = []
        var written: [String] = []
        var writer: BoundedDiagnosticWriter!
        writer = BoundedDiagnosticWriter(
            capacity: 4, maximumRecordBytes: 32,
            schedule: { scheduled.append($0) },
            write: { data in
                let line = String(decoding: data, as: UTF8.self)
                written.append(line)
                if line == "first\n" { writer.enqueue("third") }
            },
            onFailure: { XCTFail("Unexpected failure: \($0)") }
        )
        defer { writer = nil }
        writer.enqueue("first")
        writer.enqueue("second")
        scheduled.removeFirst()()
        XCTAssertEqual(written, ["first\n", "second\n", "third\n"])
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertFalse(writer.state.isDraining)
    }
}
