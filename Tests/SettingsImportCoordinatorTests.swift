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

    func testPruningRecognizesOnlyOwnedUnmodifiedFilesAndKeepsNewestTen() throws {
        let store = RecoveryBackupStore(directory: backupDirectory)
        let export = try SettingsExport(data: Self.recoveryData())
        func save(_ index: Int) throws -> URL {
            let file = try store.save(export, now: Date(timeIntervalSince1970: Double(index)))
            store.finish(file, outcome: .committed)
            return file.url
        }
        let first = try save(0)
        let manager = FileManager.default
        let manual = backupDirectory.appendingPathComponent("settings-backup-2000-01-01-000000000-\(UUID().uuidString.lowercased()).json")
        try manager.copyItem(at: first, to: manual)
        let folder = backupDirectory.appendingPathComponent("settings-backup-manual.json")
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let child = folder.appendingPathComponent("keep")
        try export.data.write(to: child)
        let symlink = backupDirectory.appendingPathComponent("settings-backup-2001-01-01-000000000-\(UUID().uuidString.lowercased()).json")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: child)
        let linked = try save(1)
        try manager.linkItem(at: linked, to: directory.appendingPathComponent("linked"))
        let modified = try save(2)
        try Data("keep".utf8).write(to: modified)
        var created = [first]
        for index in 3..<16 { created.append(try save(index)) }
        for file in created.dropLast(10) { XCTAssertFalse(manager.fileExists(atPath: file.path)) }
        for file in created.suffix(10) { XCTAssertEqual(try Data(contentsOf: file), export.data) }
        for file in [manual, linked, symlink, child] { XCTAssertEqual(try Data(contentsOf: file), export.data) }
        XCTAssertEqual(try Data(contentsOf: modified), Data("keep".utf8))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: symlink.path), child.path)
    }

    func testCurrentRecoveryRotationLeavesPriorFormatFilesAlone() throws {
        let store = RecoveryBackupStore(directory: backupDirectory)
        let backup = try SettingsExport(data: Self.recoveryData())
        let previous = try store.save(backup, now: Date(timeIntervalSince1970: 1)).url
        let currentKey = "com.frank.InputFlow.verified-recovery-v2"
        let previousKey = "com.frank.InputFlow.verified-recovery-v1"
        var data = Data(count: 32)
        let count = data.withUnsafeMutableBytes {
            getxattr(previous.path, currentKey, $0.baseAddress, $0.count, 0, 0)
        }
        XCTAssertEqual(count, data.count)
        let written = data.withUnsafeBytes {
            setxattr(previous.path, previousKey, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
        XCTAssertEqual(written, 0)
        XCTAssertEqual(removexattr(previous.path, currentKey, 0), 0)
        for i in 1...12 {
            let current = try store.save(backup, now: Date(timeIntervalSince1970: Double(i + 1)))
            store.finish(current, outcome: .committed)
        }
        XCTAssertEqual(try Data(contentsOf: previous), backup.data)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: backupDirectory.path).count, 11)
    }

    @MainActor
    func testAbortedOrFailedImportCannotEvictPriorRecoveryPoints() async throws {
        for scenario in ["stale", "cancel", "saveError", "lostLogin", "success"] {
            let folder = directory.appendingPathComponent(scenario, isDirectory: true)
            let store = RecoveryBackupStore(directory: folder)
            let firstTen = try (0..<10).map { index in
                try store.save(SettingsExport(data: Self.recoveryData("old-\(index)")),
                               now: Date(timeIntervalSince1970: Double(index)))
            }
            var revision = 0
            var commits = 0
            var loginCalls = 0
            let coordinator = SettingsImportCoordinator(
                revision: { .init(rules: revision, preferences: .init()) },
                backupDirectory: folder,
                readBackup: { _ in self.makeBackup(loginEnabled: true) },
                exportCurrentSettings: {
                    if scenario == "stale" { revision += 1 }
                    if scenario == "cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                    return try SettingsExport(data: Self.recoveryData("current"))
                },
                applyBackup: { _ in
                    XCTAssertTrue(firstTen.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 11)
                    if scenario == "saveError" { throw CocoaError(.persistentStoreSave) }
                    commits += 1
                },
                updateLoginSetting: { _ in
                    loginCalls += 1
                    if scenario == "lostLogin" { throw CocoaError(.featureUnsupported) }
                    return false
                },
                confirm: { _ in true }, present: { _, _, _ in }
            )
            let operation = Task { try await coordinator.performImport(from: self.sourceURL) }
            do {
                _ = try await operation.value
                XCTAssertEqual(scenario, "success")
            } catch {
                XCTAssertNotEqual(scenario, "success")
                if scenario == "cancel" { XCTAssertTrue(error is CancellationError) }
            }
            let committed = ["success", "lostLogin"].contains(scenario)
            XCTAssertEqual(commits, committed ? 1 : 0, scenario)
            XCTAssertEqual(loginCalls, commits)
            XCTAssertEqual(firstTen.filter { FileManager.default.fileExists(atPath: $0.url.path) }.count,
                           committed ? 9 : 10, scenario)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count,
                           scenario == "saveError" ? 11 : 10, scenario)
        }
    }

    @MainActor
    func testStaleSettingsAfterVerifiedBackupKeepEveryPreviousFile() async throws {
        let existing = try RecoveryBackupStore(directory: backupDirectory).save(
            SettingsExport(data: Self.recoveryData("earlier")), now: Date()
        )
        let manager = FileManager.default
        var observedPreparedFile = false
        let coordinator = SettingsImportCoordinator(
            revision: {
                let count = try? manager.contentsOfDirectory(atPath: self.backupDirectory.path).count
                observedPreparedFile = count == 2
                return .init(rules: observedPreparedFile ? 1 : 0, preferences: .init())
            },
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup(loginEnabled: true) },
            exportCurrentSettings: { try SettingsExport(data: Self.recoveryData()) },
            applyBackup: { _ in XCTFail("Stale import reached the store") },
            updateLoginSetting: { _ in XCTFail(); return false },
            confirm: { _ in true }, present: { _, _, _ in }
        )
        await assertImportFails(coordinator)
        XCTAssertTrue(observedPreparedFile)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: backupDirectory.path).count, 1)
        XCTAssertEqual(try Data(contentsOf: existing.url), Self.recoveryData("earlier"))
    }

    @MainActor
    func testRecoveryMustStillBeTheVerifiedFileAtThePointOfReplacement() async throws {
        for mode in ["move", "replace", "modify"] {
            let folder = directory.appendingPathComponent(mode, isDirectory: true)
            let manager = FileManager.default
            var injected = false
            var replacements = 0
            let coordinator = SettingsImportCoordinator(
                revision: {
                    if !injected, let file = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first {
                        do {
                            if mode == "modify" {
                                let handle = try FileHandle(forWritingTo: file)
                                defer { try? handle.close() }
                                try handle.write(contentsOf: Data("!".utf8))
                            } else {
                                try manager.moveItem(at: file, to: self.directory.appendingPathComponent(mode + ".saved"))
                                if mode == "replace" { try Self.recoveryData().write(to: file) }
                            }
                            injected = true
                        } catch { XCTFail("Could not inject a file change") }
                    }
                    return .init(rules: 0, preferences: .init())
                },
                backupDirectory: folder,
                readBackup: { _ in self.makeBackup(loginEnabled: true) },
                exportCurrentSettings: { try SettingsExport(data: Self.recoveryData()) },
                applyBackup: { _ in replacements += 1 },
                updateLoginSetting: { _ in replacements += 1; return false },
                confirm: { _ in true }, present: { _, _, _ in }
            )
            await assertImportFails(coordinator)
            XCTAssertTrue(injected)
            XCTAssertEqual(replacements, 0, mode)
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: folder.path).count, mode == "move" ? 0 : 1)
        }
    }

    @MainActor
    func testRepeatedStoreFailuresRetainOneRecoveryWithoutDisplacingCommittedHistory() async throws {
        let store = RecoveryBackupStore(directory: backupDirectory)
        let previous = try (0..<10).map { index in
            try store.save(SettingsExport(data: Self.recoveryData("before-\(index)")), now: Date())
        }
        let manager = FileManager.default
        for _ in 0..<6 {
            let coordinator = makeCoordinator(apply: { _ in throw CocoaError(.persistentStoreSave) })
            await assertImportFails(coordinator)
            XCTAssertEqual(try manager.contentsOfDirectory(atPath: backupDirectory.path).count, 11)
            XCTAssertTrue(previous.allSatisfy { manager.fileExists(atPath: $0.url.path) })
        }
        let success = makeCoordinator()
        _ = try await success.performImport(from: sourceURL)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: backupDirectory.path).count, 10)
        XCTAssertEqual(previous.filter { manager.fileExists(atPath: $0.url.path) }.count, 9)
    }

    func testMissingOrReplacedRecoveryFileDoesNotAuthorizePruning() throws {
        let store = RecoveryBackupStore(directory: backupDirectory)
        let snapshot = try SettingsExport(data: Self.recoveryData())
        let created = try (0...10).map { try store.save(snapshot, now: Date(timeIntervalSince1970: Double($0))) }
        let newest = try XCTUnwrap(created.last)
        try FileManager.default.removeItem(at: newest.url)
        store.finish(newest, outcome: .committed)
        try Data("not the original".utf8).write(to: newest.url)
        store.finish(newest, outcome: .committed)
        XCTAssertTrue(created.allSatisfy { FileManager.default.fileExists(atPath: $0.url.path) })
    }

    func testOldReceiptCannotDeleteOrRotateWithAnotherVerifiedFileAtTheSamePath() throws {
        let store = RecoveryBackupStore(directory: backupDirectory)
        let export = try SettingsExport(data: Self.recoveryData())
        let earlier = try (0..<10).map { _ in try store.save(export, now: Date()) }
        let original = try store.save(export, now: Date())
        let manager = FileManager.default
        try manager.moveItem(at: original.url, to: directory.appendingPathComponent("moved"))
        let replacement = try RecoveryBackupStore.writeVerified(export, to: original.url)
        store.finish(original, outcome: .cancelled)
        store.finish(original, outcome: .committed)
        XCTAssertTrue(earlier.allSatisfy { manager.fileExists(atPath: $0.url.path) })
        XCTAssertEqual(try Data(contentsOf: replacement.url), export.data)
        store.finish(replacement, outcome: .cancelled)
        XCTAssertFalse(manager.fileExists(atPath: replacement.url.path))
    }

    func testInPlaceMutationAfterReadbackCannotAcquireARecoveryReceipt() throws {
        let file = directory.appendingPathComponent("changed.json")
        let snapshot = try SettingsExport(data: Self.recoveryData())
        var injected = false
        XCTAssertThrowsError(try RecoveryBackupStore.writeVerified(snapshot, to: file, read: { url in
            let original = try Data(contentsOf: url)
            let writer = try FileHandle(forWritingTo: url)
            defer { try? writer.close() }
            try writer.write(contentsOf: Data("!".utf8))
            try writer.synchronize()
            XCTAssertEqual(try Data(contentsOf: url).count, original.count)
            injected = true
            return original
        }).requireCurrentFile())
        XCTAssertTrue(injected)
    }

    func testReadbackFailurePreservesAReplacementEntry() throws {
        let file = directory.appendingPathComponent("new.json")
        let export = try SettingsExport(data: Self.recoveryData())
        XCTAssertThrowsError(try RecoveryBackupStore.writeVerified(export, to: file, read: { url in
            try FileManager.default.removeItem(at: url)
            try Data("replacement".utf8).write(to: url)
            return export.data
        }))
        XCTAssertEqual(try Data(contentsOf: file), Data("replacement".utf8))
    }

    func testSymlinkedRecoveryDirectoryCannotReceiveOrPruneFiles() throws {
        let manager = FileManager.default
        let other = directory.appendingPathComponent("other")
        try manager.createDirectory(at: other, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: backupDirectory, withDestinationURL: other)
        let store = RecoveryBackupStore(directory: backupDirectory)
        XCTAssertThrowsError(try store.save(SettingsExport(data: Self.recoveryData()), now: Date()))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: other.path), [])
    }

    @MainActor
    func testConcurrentEditInvalidatesImportBeforeCommitOrLoginChange() async {
        for editRule in [true, false] {
            var revision = SettingsImportCoordinator.Revision(rules: 0, preferences: .init())
            let coordinator = SettingsImportCoordinator(
                revision: { revision },
                backupDirectory: backupDirectory,
                readBackup: { _ in self.makeBackup(loginEnabled: true) },
                exportCurrentSettings: {
                    await Task.yield()
                    var changed = SettingsBackupPreferences()
                    if !editRule { changed.systemWideDefaultKeyboardId = "manual" }
                    revision = .init(rules: editRule ? 1 : 0, preferences: changed)
                    return try SettingsExport(data: Self.recoveryData())
                },
                applyBackup: { _ in XCTFail("Must not overwrite the edited state") },
                updateLoginSetting: { _ in XCTFail("Must not update login"); return false },
                confirm: { _ in true }, present: { _, _, _ in }
            )
            await assertImportFails(coordinator) { error in
                guard case RuleValidationError.pendingChanges = error else { return XCTFail("\(error)") }
            }
        }
    }

    @MainActor
    func testUnavailableLoginItemStopsImportBeforeConfirmationOrReplacement() async {
        let coordinator = SettingsImportCoordinator(
            revision: { .init(rules: 0, preferences: .init(), loginStatus: .unavailable) },
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup(loginEnabled: true) },
            exportCurrentSettings: { throw SettingsBackupError.invalidFile },
            applyBackup: { _ in XCTFail("Must preserve the original rules") },
            updateLoginSetting: { _ in XCTFail("Must not change registration"); return false },
            confirm: { _ in XCTFail("Cannot offer a replacement without a recovery snapshot"); return false },
            present: { _, _, _ in }
        )
        await assertImportFails(coordinator) { error in
            guard case LoginItemModel.Failure.installedCopyRequired = error else { return XCTFail("\(error)") }
        }
    }

    @MainActor
    func testLossOfLoginStatusDuringPreparationRevokesThePendingImport() async {
        var status = LoginItemModel.Status.notRegistered
        let coordinator = SettingsImportCoordinator(
            revision: {
                var prefs = SettingsBackupPreferences()
                prefs.isLaunchAtLogin = status.isRequested
                return .init(rules: 0, preferences: prefs, loginStatus: status)
            },
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup(loginEnabled: true) },
            exportCurrentSettings: {
                status = .unavailable
                return try SettingsExport(data: Self.recoveryData())
            },
            applyBackup: { _ in XCTFail("Lost login information must stop replacement") },
            updateLoginSetting: { _ in XCTFail(); return false },
            confirm: { _ in true }, present: { _, _, _ in }
        )
        await assertImportFails(coordinator) { error in
            guard case RuleValidationError.pendingChanges = error else { return XCTFail("\(error)") }
        }
    }

    @MainActor
    func testCompactImportThatWouldOverflowOnExportCannotCommit() async throws {
        let prefix = #"{"schemaVersion":2,"app":{"shortVersion":"x","buildVersion":1},"exportedAt":"2026-01-01T00:00:00Z","preferences":{},"appRules":[],"browserRules":[{"disabled":false,"typeValue":1,"value":"example.com","sample":""#
        let suffix = #""}]}"#
        let length = SettingsBackup.maximumFileSize - 5 - prefix.utf8.count - suffix.utf8.count
        let incoming = Data((prefix + String(repeating: "x", count: length) + suffix).utf8)
        let decoded = try SettingsBackup.decode(from: incoming)
        let coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { _ in decoded },
            exportCurrentSettings: { try SettingsExport(data: Self.recoveryData()) },
            applyBackup: { _ in XCTFail("Must not make the next restoration impossible") },
            updateLoginSetting: { _ in XCTFail(); return false },
            confirm: { _ in true }, present: { _, _, _ in }
        )
        await assertImportFails(coordinator) { error in
            guard case SettingsBackupError.fileTooLarge = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testFailedRecoveryReadbackRemovesOnlyTheNewUnverifiedFile() throws {
        let older = directory.appendingPathComponent("verified.json")
        let next = directory.appendingPathComponent("new.json")
        let data = Self.recoveryData()
        try data.write(to: older)
        for _ in 0..<100 {
            XCTAssertThrowsError(try RecoveryBackupStore.writeVerified(SettingsExport(data: data), to: next, read: { _ in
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
        XCTAssertThrowsError(try RecoveryBackupStore.writeVerified(SettingsExport(data: Self.recoveryData()), to: existing))
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
    }

    @MainActor
    func testCancelledConfirmationDoesNotExportOrApplyAnything() async throws {
        var exports = 0
        var applies = 0
        let coordinator = makeCoordinator(
            export: { exports += 1; return Data() },
            apply: { _ in applies += 1 },
            confirm: { _ in false }
        )
        let outcome = try await coordinator.performImport(from: sourceURL)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(exports, 0)
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testBackupFailureStopsBeforeReplacement() async throws {
        let blockedDirectory = directory.appendingPathComponent("not-a-directory")
        try Data("occupied".utf8).write(to: blockedDirectory)
        var applies = 0
        let coordinator = makeCoordinator(backupDirectory: blockedDirectory, apply: { _ in applies += 1 })
        await assertImportFails(coordinator)
        XCTAssertEqual(applies, 0)
        XCTAssertEqual(try Data(contentsOf: blockedDirectory), Data("occupied".utf8))
    }

    @MainActor
    func testExportFailureStopsBeforeReplacement() async throws {
        var applies = 0
        let coordinator = makeCoordinator(
            export: { throw CocoaError(.fileReadUnknown) },
            apply: { _ in applies += 1 }
        )
        await assertImportFails(coordinator)
        XCTAssertEqual(applies, 0)
    }

    @MainActor
    func testOversizedRecoveryBackupStopsBeforeReplacementOrLoginChange() async throws {
        var applies = 0
        var loginCalls = 0
        let coordinator = makeCoordinator(
            loginEnabled: true,
            export: { Data(repeating: 0x20, count: SettingsBackup.maximumFileSize + 1) },
            apply: { _ in applies += 1 },
            login: { _ in loginCalls += 1; return false }
        )

        await assertImportFails(coordinator) { error in
            guard case SettingsBackupError.fileTooLarge = error else {
                return XCTFail("Expected a size rejection, got \(error)")
            }
        }
        XCTAssertEqual(applies, 0)
        XCTAssertEqual(loginCalls, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testMalformedRecoveryBackupStopsBeforeReplacement() async throws {
        var applies = 0
        let coordinator = makeCoordinator(
            export: { Data("not a settings backup".utf8) },
            apply: { _ in applies += 1 }
        )

        await assertImportFails(coordinator)
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testInvalidRulesInRecoveryBackupStopBeforeReplacement() async throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.recoveryData()) as? [String: Any])
        json["browserRules"] = [["typeValue": 1, "disabled": false, "value": "https://not-a-domain"]]
        let invalidData = try JSONSerialization.data(withJSONObject: json)
        var applies = 0
        let coordinator = makeCoordinator(export: { invalidData }, apply: { _ in applies += 1 })

        await assertImportFails(coordinator) { error in
            guard case RuleValidationError.invalidDomain = error else {
                return XCTFail("Expected rule validation to reject recovery data, got \(error)")
            }
        }
        XCTAssertEqual(applies, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDirectory.path))
    }

    @MainActor
    func testVerifiedRecoveryBytesExistBeforeRulesAreApplied() async throws {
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
        guard case let .imported(backupURL, requiresApproval) = try await coordinator.performImport(from: sourceURL) else {
            return XCTFail("Expected an import")
        }
        XCTAssertTrue(applied)
        XCTAssertFalse(requiresApproval)
        XCTAssertEqual(try Data(contentsOf: backupURL), original)
    }

    @MainActor
    func testImportsAtSameTimestampKeepDistinctRecoverySnapshots() async throws {
        var current = "before-first-import"
        let coordinator = makeCoordinator(
            export: { Self.recoveryData(current) },
            apply: { _ in current = "after-first-import" }
        )
        guard case let .imported(first, _) = try await coordinator.performImport(from: sourceURL),
              case let .imported(second, _) = try await coordinator.performImport(from: sourceURL)
        else { return XCTFail("Expected two imports") }
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Self.recoveryData("before-first-import"))
        XCTAssertEqual(try Data(contentsOf: second), Self.recoveryData("after-first-import"))
    }

    @MainActor
    func testApplyFailureRetainsRecoveryBackupAndDoesNotTouchLoginSetting() async throws {
        var loginCalls = 0
        let coordinator = makeCoordinator(
            loginEnabled: true,
            apply: { _ in throw CocoaError(.persistentStoreSave) },
            login: { _ in loginCalls += 1; return false }
        )
        await assertImportFails(coordinator)
        XCTAssertEqual(loginCalls, 0)
        let files = try FileManager.default.contentsOfDirectory(at: backupDirectory,
                                                                includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
    }

    @MainActor
    func testLoginFailureReportsPartialApplicationAndRecoveryLocation() async throws {
        var applied = false
        let coordinator = makeCoordinator(
            loginEnabled: true,
            apply: { _ in applied = true },
            login: { _ in throw CocoaError(.featureUnsupported) }
        )
        await assertImportFails(coordinator) { error in
            guard case let SettingsImportCoordinator.Failure.loginSettingFailed(backupURL, _) = error else {
                return XCTFail("Expected an explicit partial-import result")
            }
            XCTAssertTrue(applied)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path))
        }
    }

    @MainActor
    func testLoginApprovalIsNotReportedAsAlreadyEnabled() async throws {
        var requested: Bool?
        let coordinator = makeCoordinator(loginEnabled: true, login: { enabled in
            requested = enabled
            return true
        })
        guard case let .imported(_, requiresApproval) = try await coordinator.performImport(from: sourceURL) else {
            return XCTFail("Expected an import")
        }
        XCTAssertEqual(requested, true)
        XCTAssertTrue(requiresApproval)
    }

    @MainActor
    func testMissingLoginFieldDoesNotRegisterOrUnregisterAnything() async throws {
        var loginCalls = 0
        let coordinator = makeCoordinator(login: { _ in loginCalls += 1; return false })
        _ = try await coordinator.performImport(from: sourceURL)
        XCTAssertEqual(loginCalls, 0)
    }

    @MainActor
    func testRequestsArrivingDuringConfirmationAreConfirmedSeparately() async {
        var events: [String] = []
        var confirmations = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup() },
            exportCurrentSettings: { events.append("backup"); return try SettingsExport(data: Self.recoveryData()) },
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
        await coordinator.operation?.value
        XCTAssertEqual(events, ["confirm", "backup", "apply", "result", "confirm", "backup", "apply", "result"])
        XCTAssertFalse(coordinator.isBusy)
    }

    @MainActor
    func testImportFloodDuringConfirmationHasBoundedFIFOAndOneWarning() async {
        var reads: [URL] = []
        var warnings = 0
        var confirmations = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { url in reads.append(url); return self.makeBackup() },
            exportCurrentSettings: { XCTFail("Cancelled imports must not export"); return try SettingsExport(data: Data()) },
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
        await coordinator.operation?.value
        XCTAssertEqual(reads, [sourceURL] + (0..<16).map { directory.appendingPathComponent("queued-\($0).json") })
        XCTAssertEqual(warnings, 1)
        XCTAssertFalse(coordinator.isBusy)
        coordinator.requestImport(from: sourceURL)
        await coordinator.operation?.value
        XCTAssertEqual(confirmations, 18)
        XCTAssertEqual(warnings, 1)
    }

    @MainActor
    func testContinuouslyReplenishedImportsStopAtDrainLimit() async {
        var confirmations = 0
        var warnings = 0
        var coordinator: SettingsImportCoordinator!
        defer { coordinator = nil }
        coordinator = SettingsImportCoordinator(
            backupDirectory: backupDirectory,
            readBackup: { _ in self.makeBackup() },
            exportCurrentSettings: { XCTFail("Cancelled"); return try SettingsExport(data: Data()) },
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
        await coordinator.operation?.value
        XCTAssertEqual(confirmations, 32)
        XCTAssertEqual(warnings, 1)
        XCTAssertFalse(coordinator.isBusy)
    }

    @MainActor
    func testDuplicatePendingImportsShareOneConfirmation() async {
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
        await coordinator.operation?.value
        XCTAssertEqual(confirmations, 2)
    }

    @MainActor
    private func assertImportFails(_ coordinator: SettingsImportCoordinator,
                                   verify: (Error) -> Void = { _ in }) async {
        do {
            _ = try await coordinator.performImport(from: sourceURL)
            XCTFail("Import should have been rejected")
        } catch { verify(error) }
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
            exportCurrentSettings: { try SettingsExport(data: export()) },
            applyBackup: { try apply($0.backup) },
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
        {"schemaVersion":2,"app":{"shortVersion":"\(revision)","buildVersion":1},
        "exportedAt":"2026-01-01T00:00:00Z","preferences":{},"appRules":[],"browserRules":[]}
        """.utf8)
    }

    @MainActor
    private func makeBackup(loginEnabled: Bool? = nil) -> SettingsBackup {
        var preferences = SettingsBackupPreferences()
        preferences.isLaunchAtLogin = loginEnabled
        return SettingsBackup(app: .current, preferences: preferences, appRules: [], browserRules: [])
    }
}
