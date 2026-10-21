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
    func testVerifiedRecoveryBytesExistBeforeRulesAreApplied() throws {
        let original = Data("current-settings".utf8)
        var applied = false
        let coordinator = makeCoordinator(export: { original }, apply: { _ in
            let files = try FileManager.default.contentsOfDirectory(at: self.backupDirectory,
                                                                    includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(files.first)), original)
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
            export: { Data(current.utf8) },
            apply: { _ in current = "after-first-import" }
        )
        guard case let .imported(first, _) = try coordinator.performImport(from: sourceURL),
              case let .imported(second, _) = try coordinator.performImport(from: sourceURL)
        else { return XCTFail("Expected two imports") }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Data("before-first-import".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("after-first-import".utf8))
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
            exportCurrentSettings: { events.append("backup"); return Data("original".utf8) },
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
    private func makeCoordinator(
        backupDirectory: URL? = nil,
        loginEnabled: Bool? = nil,
        export: @escaping () throws -> Data = { Data("original".utf8) },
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

    @MainActor
    private func makeBackup(loginEnabled: Bool? = nil) -> SettingsBackup {
        var preferences = SettingsBackupPreferences()
        preferences.isLaunchAtLogin = loginEnabled
        return SettingsBackup(app: .unknown, preferences: preferences, appRules: [], browserRules: [])
    }
}
