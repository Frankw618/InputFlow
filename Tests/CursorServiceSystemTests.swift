import Darwin
import MachO
import XCTest
@testable import Input_Source_Pro

final class CursorServiceSystemTests: XCTestCase {
    func testDeletedUnrelatedImageDoesNotBlockDiscoveryOrFinalScan() throws {
        let fixture = Fixture()
        fixture.pids.append(43)
        fixture.missingPath = { try Self.readMissingPath() }
        let system = fixture.makeSystem()
        assertUnresponsive(system.observe(), identity: fixture.target)
        XCTAssertEqual(system.terminate(fixture.target), .sent)
        XCTAssertEqual(fixture.signals, [42])
    }

    func testUnreadableOrPossiblyMatchingImageStillBlocksBothScans() {
        let unknowns: [() throws -> CursorServiceIdentity?] = [
            { try Self.readMissingPath(code: EPERM) },
            { try Self.readMissingPath(known: nil) },
            { try Self.readMissingPath(known: []) },
            { try Self.readMissingPath(known: [Self.foreign, Self.target]) },
            { try Self.readMissingPath(image: nil) },
            { try Self.readMissingPath(changedImage: true) },
            { try Self.readMissingPath(changedInstance: true) },
            { try Self.readMissingPath(command: "CursorUIViewSer") },
            { try Self.readMissingPath(command: "") },
        ]
        for unknown in unknowns {
            let fixture = Fixture()
            let system = fixture.makeSystem()
            assertUnresponsive(system.observe(), identity: fixture.target)
            fixture.pids.append(43)
            fixture.missingPath = unknown
            guard case .deferred = system.terminate(fixture.target),
                  case .unavailable = fixture.makeSystem().observe() else {
                return XCTFail("Unverified process cannot be excluded")
            }
            XCTAssertTrue(fixture.signals.isEmpty)
        }
    }

    func testTruncatedOrMalformedMachOIsNotNegativeEvidence() {
        var header = mach_header_64()
        header.magic = MH_MAGIC_64
        header.filetype = UInt32(MH_EXECUTE)
        header.ncmds = 1
        header.sizeofcmds = UInt32(MemoryLayout<uuid_command>.size)
        var command = uuid_command()
        command.cmd = UInt32(LC_UUID)
        command.cmdsize = header.sizeofcmds
        command.uuid = Self.target.uuid
        var bytes = withUnsafeBytes(of: header) { Data($0) }
        let block = withUnsafeBytes(of: command) { Data($0) }
        bytes.append(block)
        XCTAssertEqual(bytes.withUnsafeBytes(CursorServiceImage.sliceUUID), Self.target)
        for cut in 0..<bytes.count {
            XCTAssertNil(bytes.prefix(cut).withUnsafeBytes(CursorServiceImage.sliceUUID))
        }
        command.cmdsize = 0
        bytes = withUnsafeBytes(of: header) { Data($0) } + withUnsafeBytes(of: command) { Data($0) }
        XCTAssertNil(bytes.withUnsafeBytes(CursorServiceImage.sliceUUID))
    }

    private static let target = UUID()
    private static let foreign = UUID()

    private static func readMissingPath(
        code: Int32 = ENOENT, known: Set<UUID>? = [target], image: UUID? = foreign,
        changedImage: Bool = false, changedInstance: Bool = false, command: String = "OtherExtension"
    ) throws -> CursorServiceIdentity? {
        var info = proc_bsdinfo()
        info.pbi_pid = 43
        info.pbi_uid = 501
        info.pbi_start_tvsec = 12
        withUnsafeMutableBytes(of: &info.pbi_comm) { $0.copyBytes(from: command.utf8.prefix($0.count)) }
        var reads = 0
        return try CursorServiceSystem.readIdentity(
            pid: 43, bsd: { _ in
                defer { if changedInstance { info.pbi_start_tvsec += 1 } }
                return info
            },
            path: { throw CursorServiceIssue(stage: .inspectProcess, reason: .systemError, code: code, pid: $0) },
            image: { _ in
                reads += 1
                return image.map { .init(uuid: $0, started: changedImage ? UInt64(reads) : 99) }
            },
            targetImages: { known }
        )
    }

    func testStableTargetUsesCachedIdentityWithoutRepeatedEnumeration() {
        let fixture = Fixture()
        let system = fixture.makeSystem()

        assertUnresponsive(system.observe(), identity: fixture.target)
        assertUnresponsive(system.observe(), identity: fixture.target)

        XCTAssertEqual(fixture.enumerations, 1)
        XCTAssertEqual(fixture.probes, [42, 42])
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testSameNameAtAnotherPathAndAnotherUsersProcessAreIgnored() {
        let fixture = Fixture()
        fixture.identities = [
            42: fixture.identity(path: "/tmp/CursorUIViewService"),
            43: fixture.identity(pid: 43, uid: 502),
        ]
        fixture.pids = [42, 43]

        guard case .absent = fixture.makeSystem().observe() else {
            return XCTFail("Only the exact system executable and current user may be selected")
        }
        XCTAssertTrue(fixture.probes.isEmpty)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testPIDReuseDiscardsTheCachedInstance() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        assertUnresponsive(system.observe(), identity: fixture.target)

        let replacement = fixture.identity(startSeconds: 200)
        fixture.identities[42] = replacement
        assertUnresponsive(system.observe(), identity: replacement)

        XCTAssertEqual(fixture.enumerations, 2)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testIdentityChangeDuringObservationIsUnknown() {
        let fixture = Fixture()
        fixture.onProbe = { _ in fixture.identities[42] = fixture.identity(startSeconds: 200) }

        guard case .unavailable = fixture.makeSystem().observe() else {
            return XCTFail("A sample must belong to the same process instance throughout")
        }
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testDuplicateTargetsAreUnavailable() {
        let fixture = Fixture()
        fixture.identities[43] = fixture.identity(pid: 43)
        fixture.pids = [42, 43]

        guard case .unavailable = fixture.makeSystem().observe() else {
            return XCTFail("An ambiguous target must not be selected")
        }
        XCTAssertTrue(fixture.probes.isEmpty)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testUnavailableDetectorNeverSignals() {
        let fixture = Fixture()
        fixture.probeFailure = Fixture.Failure()

        guard case .unavailable = fixture.makeSystem().observe() else {
            return XCTFail("Unsupported detection must remain unknown")
        }
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testTerminationRequiresAnObservedTarget() {
        let fixture = Fixture()
        guard case .cancelled = fixture.makeSystem().terminate(fixture.target) else {
            return XCTFail("A caller cannot terminate an unobserved process")
        }
        XCTAssertTrue(fixture.probes.isEmpty)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testRecoveredTargetIsNotTerminated() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.unresponsive = false

        guard case .cancelled = system.terminate(fixture.target) else {
            return XCTFail("The final responsiveness check must cancel recovery")
        }
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testNewDuplicateBeforeTerminationPreventsSignal() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.identities[43] = fixture.identity(pid: 43)
        fixture.pids = [42, 43]

        XCTAssertEqual(system.terminate(fixture.target),
                       .deferred(CursorServiceIssue(stage: .enumerateProcesses, reason: .ambiguousTargets)))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testUnknownProcessDuringFinalScanDoesNotLatchFailure() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.pids = [42, 43]
        fixture.identityFailures[43] = Fixture.Failure()

        let result = system.terminate(fixture.target)

        XCTAssertEqual(result, .deferred(CursorServiceIssue(stage: .inspectProcess, reason: .unexpectedFailure, pid: 43)))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testCompleteScanCanProceedAfterAnUnknownProcessBecomesKnownUnrelated() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.pids = [42, 43]
        let unreadable = CursorServiceIssue(stage: .inspectProcess, reason: .systemError, code: EPERM, pid: 43)
        fixture.identityFailures[43] = unreadable

        XCTAssertEqual(system.terminate(fixture.target), .deferred(unreadable))
        XCTAssertTrue(fixture.signals.isEmpty)

        fixture.identityFailures.removeValue(forKey: 43)
        fixture.identities[43] = fixture.identity(pid: 43, path: "/fixture/UnrelatedService")

        XCTAssertEqual(system.terminate(fixture.target), .sent)
        XCTAssertEqual(fixture.signals, [42])
    }

    func testUnknownProcessCannotHideASecondTarget() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.pids = [42, 43]
        fixture.identityFailures[43] = Fixture.Failure()

        guard case .deferred = system.terminate(fixture.target) else {
            return XCTFail("An unreadable PID must keep the scan incomplete")
        }
        fixture.identityFailures.removeValue(forKey: 43)
        fixture.identities[43] = fixture.identity(pid: 43)

        XCTAssertEqual(system.terminate(fixture.target),
                       .deferred(CursorServiceIssue(stage: .enumerateProcesses, reason: .ambiguousTargets)))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testEnumerationFailureIsUnknownDuringObservationAndDeferredBeforeSignal() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        fixture.listFailure = Fixture.Failure()

        XCTAssertEqual(system.observe(),
                       .unavailable(CursorServiceIssue(stage: .enumerateProcesses, reason: .unexpectedFailure)))
        fixture.listFailure = nil
        assertUnresponsive(system.observe(), identity: fixture.target)
        let interrupted = CursorServiceIssue(stage: .enumerateProcesses, reason: .systemError, code: EINTR)
        fixture.listFailure = interrupted

        XCTAssertEqual(system.terminate(fixture.target), .deferred(interrupted))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testInvalidTargetIdentityDoesNotBecomeAnAbsentService() {
        let fixture = Fixture()
        fixture.identities[42] = fixture.identity(startSeconds: 0)

        XCTAssertEqual(fixture.makeSystem().observe(),
                       .unavailable(CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: 42)))
        XCTAssertTrue(fixture.probes.isEmpty)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testMismatchedPIDDoesNotAuthorizeSignal() {
        let fixture = Fixture()
        fixture.identities[42] = fixture.identity(pid: 43)

        XCTAssertEqual(fixture.makeSystem().observe(),
                       .unavailable(CursorServiceIssue(stage: .inspectProcess, reason: .invalidResponse, pid: 42)))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testUnavailableTargetMetadataDefersTheFinalCheck() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        for reason in [CursorServiceIssue.Reason.processChanged, .invalidResponse] {
            let failure = CursorServiceIssue(stage: .inspectProcess, reason: reason, pid: 42)
            fixture.identityFailures[42] = failure
            XCTAssertEqual(system.terminate(fixture.target), .deferred(failure))
        }
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testTransientFinalResponsivenessFailureDoesNotAuthorizeSignal() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        let unavailable = CursorServiceIssue(stage: .checkResponsiveness, reason: .processNotRegistered, pid: 42)
        fixture.probeFailure = unavailable

        XCTAssertEqual(system.terminate(fixture.target), .deferred(unavailable))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testUnsupportedDetectorRemainsAnExplicitBlockingFailure() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        let unavailable = CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable)
        fixture.probeFailure = unavailable

        XCTAssertEqual(system.terminate(fixture.target), .failed(unavailable))
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testReplacementDuringFinalProbeIsNotTerminated() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.onProbe = { _ in fixture.identities[42] = fixture.identity(startSeconds: 200) }

        guard case .cancelled = system.terminate(fixture.target) else {
            return XCTFail("Re-read process identity after the final probe")
        }
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testDisableGateCanCancelAfterEverySystemCheck() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        var gateCalls = 0

        let result = system.terminate(fixture.target) { _ in
            gateCalls += 1
            return .cancelled
        }

        guard case .cancelled = result else { return XCTFail("Expected authorization cancellation") }
        XCTAssertEqual(gateCalls, 1)
        XCTAssertEqual(fixture.probes.count, 2)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    func testConfirmedTargetSignalsOnlyTheExactPIDAndInvalidatesCache() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()

        guard case .sent = system.terminate(fixture.target) else { return XCTFail("Expected a signal") }

        XCTAssertEqual(fixture.signals, [42])
        XCTAssertEqual(fixture.enumerations, 2)
        _ = system.observe()
        XCTAssertEqual(fixture.enumerations, 3)
    }

    func testSignalFailureDoesNotReportRecovery() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.signalFailure = Fixture.Failure()

        XCTAssertEqual(system.terminate(fixture.target),
                       .failed(CursorServiceIssue(stage: .sendSignal, reason: .unexpectedFailure, pid: 42)))
        XCTAssertEqual(fixture.signals, [42])
    }

    func testTargetDisappearingAtSignalBoundaryCancelsInsteadOfFailing() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.signalFailure = CursorServiceIssue(stage: .sendSignal, reason: .systemError, code: ESRCH, pid: 42)

        XCTAssertEqual(system.terminate(fixture.target), .cancelled)
        XCTAssertEqual(fixture.signals, [42])
        fixture.signalFailure = nil
        fixture.identities.removeAll()
        XCTAssertEqual(system.observe(), .absent)
    }

    func testActualSignalPermissionDenialIsNotADeferredQueryFailure() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        let denied = CursorServiceIssue(stage: .sendSignal, reason: .systemError, code: EPERM, pid: 42)
        fixture.signalFailure = denied

        XCTAssertEqual(system.terminate(fixture.target), .failed(denied))
        XCTAssertEqual(fixture.signals, [42])
    }

    func testPrivilegeChangesPreventFurtherDetectionAndTermination() {
        let fixture = Fixture()
        let system = fixture.makeSystem()
        _ = system.observe()
        fixture.effectiveUID = 0

        guard case .unavailable = system.observe() else { return XCTFail("Expected unavailable session") }
        guard case .failed = system.terminate(fixture.target) else { return XCTFail("Expected refused signal") }
        XCTAssertEqual(fixture.probes.count, 1)
        XCTAssertTrue(fixture.signals.isEmpty)
    }

    private func assertUnresponsive(
        _ observation: CursorServiceObservation,
        identity: CursorServiceIdentity,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .unresponsive(actual) = observation else {
            return XCTFail("Expected an unresponsive target", file: file, line: line)
        }
        XCTAssertEqual(actual, identity, file: file, line: line)
    }

    /// All process reads, responsiveness checks and signals are in-memory.
    /// No test in this file constructs the live system dependencies.
    private final class Fixture {
        struct Failure: Error {}

        var effectiveUID: UInt32 = 501
        var pids: [Int32] = [42]
        var identities: [Int32: CursorServiceIdentity] = [:]
        var enumerations = 0
        var probes: [Int32] = []
        var signals: [Int32] = []
        var unresponsive = true
        var onProbe: ((Int32) -> Void)?
        var missingPath: (() throws -> CursorServiceIdentity?)?
        var listFailure: Error?
        var identityFailures: [Int32: Error] = [:]
        var probeFailure: Error?
        var signalFailure: Error?

        var target: CursorServiceIdentity { identity() }

        init() { identities[42] = identity() }

        func identity(
            pid: Int32 = 42,
            uid: UInt32 = 501,
            startSeconds: UInt64 = 100,
            path: String = CursorServiceSystem.executablePath
        ) -> CursorServiceIdentity {
            CursorServiceIdentity(pid: pid, uid: uid, startSeconds: startSeconds,
                                  startMicroseconds: 123, executablePath: path)
        }

        func makeSystem() -> CursorServiceSystem {
            CursorServiceSystem(dependencies: .init(
                userID: { 501 },
                effectiveUserID: { self.effectiveUID },
                listProcessIDs: { uid in
                    XCTAssertEqual(uid, 501)
                    self.enumerations += 1
                    if let error = self.listFailure { throw error }
                    return self.pids
                },
                readIdentity: { pid in
                    if pid == 43, let missingPath = self.missingPath { return try missingPath() }
                    if let error = self.identityFailures[pid] { throw error }
                    return self.identities[pid]
                },
                isUnresponsive: { pid in
                    self.probes.append(pid)
                    if let error = self.probeFailure { throw error }
                    self.onProbe?(pid)
                    return self.unresponsive
                },
                sendKill: { pid in
                    self.signals.append(pid)
                    if let error = self.signalFailure { throw error }
                }
            ))
        }
    }
}
