import AppKit
import XCTest
@testable import Input_Source_Pro

final class SettingsImportCoordinatorTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("inputflow-import-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    @MainActor
    func testFailedRecoveryReadbackRemovesOnlyTheNewUnverifiedFile() throws {
        let older = directory.appendingPathComponent("verified.json")
        let next = directory.appendingPathComponent("new.json")
        let data = Self.recoveryData()
        try data.write(to: older)
        for _ in 0..<100 {
            XCTAssertThrowsError(try SettingsImportCoordinator.writeVerifiedRecoveryBackup(data, to: next, read: { _ in
                throw CocoaError(.fileReadNoPermission)
            })) { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: next.path))
        }
        XCTAssertEqual(try Data(contentsOf: older), data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["verified.json"])
    }

    @MainActor
    func testRecoveryVerificationNeverOverwritesAnExistingFile() throws {
        let existing = directory.appendingPathComponent("existing.json")
        try Data("keep".utf8).write(to: existing)
        XCTAssertThrowsError(try SettingsImportCoordinator.writeVerifiedRecoveryBackup(Self.recoveryData(), to: existing))
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
    }

    @MainActor
    func testCancelledConfirmationDoesNotExportOrApplyAnything() throws {
        var exports = 0
        var applies = 0
        let coordinator = makeCoordinator(
            export: { exports += 1; return Data() },
            apply: { _ in applies += 1 },
            confirm: { _ in false }
        )
        XCTAssertEqual(try coordinator.performImport(from: sourceURL), .cancelled)
        XCTAssertEqual(exports, 0)
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testBackupFailureStopsBeforeReplacement() throws {
        let blockedDirectory = directory.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blockedDirectory)
        var applies = 0
        let coordinator = makeCoordinator(backupDirectory: blockedDirectory, apply: { _ in applies += 1 })
        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL))
        XCTAssertEqual(applies, 0)
        XCTAssertEqual(try Data(contentsOf: blockedDirectory), Data("occupied".utf8))
    }

    @MainActor
    func testExportFailureStopsBeforeReplacement() throws {
        var applies = 0
        let coordinator = makeCoordinator(
            export: { throw CocoaError(.fileReadUnknown) },
            apply: { _ in applies += 1 }
        )
        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL))
        XCTAssertEqual(applies, 0)
    }

    @MainActor
    func testOversizedRecoveryBackupStopsBeforeReplacementOrLoginChange() throws {
        var applies = 0
        var loginCalls = 0
        let coordinator = makeCoordinator(
            loginEnabled: true,
            export: { Data(repeating: 0x20, count: SettingsBackup.maximumFileSize + 1) },
            apply: { _ in applies += 1 },
            login: { _ in loginCalls += 1; return false }
        )

        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL)) { error in
            guard case SettingsBackupError.fileTooLarge = error else {
                return XCTFail("Expected a size rejection, got \(error)")
            }
        }
        XCTAssertEqual(applies, 0)
        XCTAssertEqual(loginCalls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testMalformedRecoveryBackupStopsBeforeReplacement() throws {
        var applies = 0
        let coordinator = makeCoordinator(
            export: { Data("not a settings backup".utf8) },
            apply: { _ in applies += 1 }
        )

        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL))
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testInvalidRulesInRecoveryBackupStopBeforeReplacement() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.recoveryData()) as? [String: Any])
        json["browserRules"] = [["typeValue": 1, "value": "https://not-a-domain"]]
        let invalidData = try JSONSerialization.data(withJSONObject: json)
        var applies = 0
        let coordinator = makeCoordinator(export: { invalidData }, apply: { _ in applies += 1 })

        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL)) { error in
            guard case RuleValidationError.invalidDomain = error else {
                return XCTFail("Expected rule validation to reject recovery data, got \(error)")
            }
        }
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testVerifiedRecoveryBytesExistBeforeRulesAreApplied() throws {
        let original = Self.recoveryData("current-settings")
        var applied = false
        let coordinator = makeCoordinator(export: { original }, apply: { _ in
            let files = try FileManager.default.contentsOfDirectory(at: self.backupDirectory,
                                                                    includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), original)
            XCTAssertNoThrow(try SettingsBackup.decode(from: SettingsBackup.readData(from: XCTUnwrap(files.first))))
            applied = true
        })
        guard case let .imported(backupURL, requiresApproval) = try coordinator.performImport(from: sourceURL) else {
            return XCTFail("Expected an import")
        }
        XCTAssertTrue(applied)
        XCTAssertFalse(requiresApproval)
        XCTAssertEqual(try Data(contentsOf: backupURL), original)
    }

    @MainActor
    func testImportsAtSameTimestampKeepDistinctRecoverySnapshots() throws {
        var current = "before-first-import"
        let coordinator = makeCoordinator(
            export: { Self.recoveryData(current) },
            apply: { _ in current = "after-first-import" }
        )
        guard case let .imported(first, _) = try coordinator.performImport(from: sourceURL),
              case let .imported(second, _) = try coordinator.performImport(from: sourceURL)
        else { return XCTFail("Expected two imports") }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Self.recoveryData("before-first-import"))
        XCTAssertEqual(try Data(contentsOf: second), Self.recoveryData("after-first-import"))
    }

    @MainActor
    func testApplyFailureRetainsRecoveryBackupAndDoesNotTouchLoginSetting() throws {
        var loginCalls = 0
        let coordinator = makeCoordinator(
            loginEnabled: true,
            apply: { _ in throw CocoaError(.persistentStoreSave) },
            login: { _ in loginCalls += 1; return false }
        )
        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL))
        XCTAssertEqual(loginCalls, 0)
        let files = try FileManager.default.contentsOfDirectory(at: backupDirectory,
                                                                includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
    }

    @MainActor
    func testLoginFailureReportsPartialApplicationAndRecoveryLocation() throws {
        var applied = false
        let coordinator = makeCoordinator(
            loginEnabled: true,
            apply: { _ in applied = true },
            login: { _ in throw CocoaError(.featureUnsupported) }
        )
        XCTAssertThrowsError(try coordinator.performImport(from: sourceURL)) { error in
            guard case let SettingsImportCoordinator.Failure.loginSettingFailed(backupURL, _) = error else {
                return XCTFail("Expected an explicit partial-import result")
            }
            XCTAssertTrue(applied)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        }
    }

    @MainActor
    func testLoginApprovalIsNotReportedAsAlreadyEnabled() throws {
        var requested: Bool?
        let coordinator = makeCoordinator(loginEnabled: true, login: { enabled in
            requested = enabled
            return true
        })
        guard case let .imported(_, requiresApproval) = try coordinator.performImport(from: sourceURL) else {
            return XCTFail("Expected an import")
        }
        XCTAssertEqual(requested, true)
        XCTAssertTrue(requiresApproval)
    }

    @MainActor
    func testMissingLoginFieldDoesNotRegisterOrUnregisterAnything() throws {
        var loginCalls = 0
        let coordinator = makeCoordinator(login: { _ in loginCalls += 1; return false })
        _ = try coordinator.performImport(from: sourceURL)
        XCTAssertEqual(loginCalls, 0)
    }

    @MainActor
    func testRequestsArrivingDuringConfirmationAreConfirmedSeparately() {
        var events: [String] = []
        var confirmations = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup() },
            exportCurrentSettings: { events.append("backup"); return Self.recoveryData() },
            applyBackup: { _ in events.append("apply") },
            updateLoginSetting: { _ in XCTFail("No login field"); return false },
            confirm: { _ in
                confirmations += 1
                events.append("confirm")
                XCTAssertTrue(coordinator.isBusy)
                if confirmations == 1 { coordinator.requestImport(from: self.sourceURL) }
                return true
            },
            present: { _, _, _ in events.append("result") }
        )
        coordinator.requestImport(from: sourceURL)
        XCTAssertEqual(events, ["confirm", "backup", "apply", "result", "confirm", "backup", "apply", "result"])
        XCTAssertFalse(coordinator.isBusy)
    }

    @MainActor
    func testImportFloodDuringConfirmationHasBoundedFIFOAndOneWarning() {
        var reads: [URL] = []
        var warnings = 0
        var confirmations = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { url in reads.append(url); return self.makeBackup() },
            exportCurrentSettings: { XCTFail("Cancelled imports must not export"); return Data() },
            applyBackup: { _ in XCTFail("Cancelled imports must not apply") },
            updateLoginSetting: { _ in XCTFail("No login change"); return false },
            confirm: { _ in
                confirmations += 1
                if confirmations == 1 {
                    for index in 0..<1_000 {
                        coordinator.requestImport(from: self.directory.appendingPathComponent("queued-\(index).json"))
                    }
                }
                return false
            },
            present: { _, _, style in
                XCTAssertEqual(style, .warning)
                warnings += 1
                // A nested overload notice must not start another queue.
                coordinator.requestImport(from: self.sourceURL)
            }
        )
        coordinator.requestImport(from: sourceURL)
        XCTAssertEqual(reads, [sourceURL] + (0..<16).map { directory.appendingPathComponent("queued-\($0).json") })
        XCTAssertEqual(warnings, 1)
        XCTAssertFalse(coordinator.isBusy)
        coordinator.requestImport(from: sourceURL)
        XCTAssertEqual(confirmations, 18)
        XCTAssertEqual(warnings, 1)
    }

    @MainActor
    func testContinuouslyReplenishedImportsStopAtDrainLimit() {
        var confirmations = 0
        var warnings = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup() },
            exportCurrentSettings: { XCTFail("Cancelled"); return Data() },
            applyBackup: { _ in XCTFail("Cancelled") },
            updateLoginSetting: { _ in false },
            confirm: { _ in
                confirmations += 1
                coordinator.requestImport(from: self.sourceURL)
                return false
            },
            present: { _, _, _ in warnings += 1 }
        )
        coordinator.requestImport(from: sourceURL)
        XCTAssertEqual(confirmations, 32)
        XCTAssertEqual(warnings, 1)
        XCTAssertFalse(coordinator.isBusy)
    }

    @MainActor
    func testDuplicatePendingImportsShareOneConfirmation() {
        var confirmations = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = makeCoordinator(confirm: { _ in
            confirmations += 1
            if confirmations == 1 {
                for _ in 0..<1_000 { coordinator.requestImport(from: self.sourceURL) }
            }
            return false
        })
        coordinator.requestImport(from: sourceURL)
        XCTAssertEqual(confirmations, 2)
    }

    @MainActor
    private func makeCoordinator(
        backupDirectory: URL? = nil,
        loginEnabled: Bool? = nil,
        export: @escaping () throws -> Data = { SettingsImportCoordinatorTests.recoveryData() },
        apply: @escaping (SettingsBackup) throws -> Void = { _ in },
        login: @escaping (Bool) throws -> Bool = { _ in false },
        confirm: @escaping (SettingsBackup) -> Bool = { _ in true }
    ) -> SettingsImportCoordinator {
        SettingsImportCoordinator(
            backupDirectory: backupDirectory ?? self.backupDirectory,
            readBackup: { _ in self.makeBackup(loginEnabled: loginEnabled) },
            exportCurrentSettings: export,
            applyBackup: apply,
            updateLoginSetting: login,
            confirm: confirm,
            present: { _, _, _ in },
            now: { Date(timeIntervalSince1970: 1_000) }
        )
    }

    private var sourceURL: URL { directory.appendingPathComponent("source.json") }
    private var backupDirectory: URL { directory.appendingPathComponent("Backups", isDirectory: true) }

    private static func recoveryData(_ revision: String = "original") -> Data {
        Data("""
        {"schemaVersion":1,"app":{"shortVersion":"\(revision)","buildVersion":1},
        "exportedAt":"2026-01-01T00:00:00Z","preferences":{},"appRules":[],"browserRules":[]}
        """.utf8)
    }

    @MainActor
    private func makeBackup(loginEnabled: Bool? = nil) -> SettingsBackup {
        var preferences = SettingsBackupPreferences()
        preferences.isLaunchAtLogin = loginEnabled
        return SettingsBackup(app: .unknown, preferences: preferences, appRules: [], browserRules: [])
    }
}
