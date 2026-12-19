import XCTest
@testable import Input_Source_Pro

final class CursorLagFixTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL!
    private var defaults: MemoryDefaults!

    override func setUpWithError() throws {
        // Foundation normalizes macOS's temporary URL back to /var, which is
        // a symlink. Use a physical path for the real shell's symlink checks.
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("inputflow-cursor-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("UIKit.plist")
        defaults = MemoryDefaults(testName: "InputFlow.CursorLagFixTests")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
        defaults = nil
    }

    @MainActor
    func testMissingFileReadsOffWithoutAuthorization() throws {
        var calls = 0
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in calls += 1 }
        XCTAssertEqual(try service.status().setting.value, .missing)
        XCTAssertFalse(try service.status().hasRestorationSnapshot)
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testEnableAndRestoreOriginalTrueAcrossServiceInstances() async throws {
        try write(["OtherFeature": ["Enabled": true],
                   "redesigned_text_cursor": ["Enabled": true, "Other": "keep"]])
        let service = makeService()
        let enabled = try await service.setEnabled(true)
        XCTAssertTrue(enabled.changed)
        XCTAssertEqual(try service.status().setting.value, .disabled)
        XCTAssertNotNil(defaults.object(forKey: CursorLagFixService.snapshotKey))

        let reopened = makeService()
        let restored = try await reopened.setEnabled(false)
        XCTAssertTrue(restored.changed)
        XCTAssertEqual(try reopened.status().setting.value, .enabled)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        let root = try read()
        XCTAssertEqual((root["redesigned_text_cursor"] as? [String: Any])?["Other"] as? String, "keep")
        XCTAssertEqual((root["OtherFeature"] as? [String: Any])?["Enabled"] as? Bool, true)
    }

    @MainActor
    func testMissingOriginalFieldIsRemovedWithoutDeletingSiblingKeys() async throws {
        try write(["redesigned_text_cursor": ["Other": "keep"], "Unrelated": 42])
        let service = makeService()
        _ = try await service.setEnabled(true)
        _ = try await makeService().setEnabled(false)
        let root = try read()
        let flag = try XCTUnwrap(root["redesigned_text_cursor"] as? [String: Any])
        XCTAssertNil(flag["Enabled"])
        XCTAssertEqual(flag["Other"] as? String, "keep")
        XCTAssertEqual(root["Unrelated"] as? Int, 42)
    }

    @MainActor
    func testExternallyDisabledWithoutSnapshotRestoresSystemDefault() async throws {
        try write(["redesigned_text_cursor": ["Enabled": false, "Other": true]])
        let service = makeService()
        XCTAssertFalse(try service.status().hasRestorationSnapshot)
        _ = try await service.setEnabled(false)
        XCTAssertEqual(try service.status().setting.value, .missing)
        XCTAssertEqual((try read()["redesigned_text_cursor"] as? [String: Any])?["Other"] as? Bool, true)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testAuthorizationCancellationDoesNotEnableOrClaimRestart() async throws {
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in
            throw CursorLagFixService.Failure.cancelled
        }
        let model = CursorLagFixModel(service: service, defaults: defaults, bootSessionIdentifier: { "test-boot" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertFalse(model.isEnabled)
        XCTAssertFalse(model.requiresRestart)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotNil(model.status)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    @MainActor
    func testCancellationAfterExternalChangeRefreshesStateAndDropsNewSnapshot() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Self.apply(request)
            throw CursorLagFixService.Failure.cancelled
        }
        let model = CursorLagFixModel(service: service, defaults: defaults, bootSessionIdentifier: { "test-boot" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertTrue(model.isEnabled)
        XCTAssertEqual(model.status?.hasRestorationSnapshot, false)
        XCTAssertFalse(model.requiresRestart)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testCommandFailureAndFailedVerificationStayExplicitlyUnknown() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        for failsCommand in [true, false] {
            let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in
                if failsCommand { throw CursorLagFixService.Failure.commandFailed("fixture failure") }
                // A successful exit without a changed file must fail verification.
            }
            let model = CursorLagFixModel(service: service, defaults: defaults, bootSessionIdentifier: { "test-boot" })
            model.refresh()
            await model.setEnabled(true)
            XCTAssertFalse(model.isEnabled)
            XCTAssertFalse(model.requiresRestart)
            XCTAssertNil(model.status)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        }
    }

    @MainActor
    func testPartialFailureKeepsOriginalSnapshotForRecovery() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Self.apply(request)
            throw CursorLagFixService.Failure.commandFailed("after write")
        }
        do {
            _ = try await service.setEnabled(true)
            XCTFail("Expected failure")
        } catch {}
        XCTAssertNotNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        _ = try await makeService().setEnabled(false)
        XCTAssertEqual(try makeService().status().setting.value, .enabled)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testEnableWriteThenFailureKeepsRestartReminderAfterRefreshAndRelaunch() async throws {
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Self.runFixtureShell(request)
            throw CursorLagFixService.Failure.commandFailed("fixture failure after writing")
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertNil(model.status)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertNotNil(defaults.object(forKey: CursorLagFixService.snapshotKey))

        model.refresh()
        XCTAssertTrue(model.isEnabled)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.requiresRestart)

        let relaunched = CursorLagFixModel(service: makeService(), defaults: defaults,
                                           bootSessionIdentifier: { "boot-one" })
        XCTAssertTrue(relaunched.requiresRestart)
        let rebooted = CursorLagFixModel(service: makeService(), defaults: defaults,
                                         bootSessionIdentifier: { "boot-two" })
        XCTAssertFalse(rebooted.requiresRestart)
        XCTAssertEqual(try service.status().setting.value, .disabled)
    }

    @MainActor
    func testRestoreWriteThenFailureAlsoRequiresRestart() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true], "Other": "keep"])
        _ = try await makeService().setEnabled(true)
        let originalSnapshot = defaults.object(forKey: CursorLagFixService.snapshotKey) as? Data
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Self.runFixtureShell(request)
            throw CursorLagFixService.Failure.commandFailed("fixture failure after restoring")
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(false)
        XCTAssertNil(model.status)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertEqual(defaults.object(forKey: CursorLagFixService.snapshotKey) as? Data, originalSnapshot)

        model.refresh()
        XCTAssertFalse(model.isEnabled)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertEqual(try service.status().setting.value, .enabled)
        XCTAssertEqual(try read()["Other"] as? String, "keep")
        // An explicitly retried restore finishes snapshot cleanup without
        // dropping the restart reminder from the earlier effective write.
        await model.setEnabled(false)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        XCTAssertTrue(model.requiresRestart)
    }

    @MainActor
    func testUncertainFailureWithUnreadableResultConservativelyRemembersRestart() async throws {
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Data("partial invalid write".utf8).write(to: request.fileURL)
            throw CursorLagFixService.Failure.commandFailed("fixture interrupted write")
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertNil(model.status)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNotNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        model.refresh()
        XCTAssertTrue(model.requiresRestart)
        XCTAssertNil(model.status)
        let relaunched = CursorLagFixModel(service: makeService(), defaults: defaults,
                                           bootSessionIdentifier: { "boot-one" })
        XCTAssertTrue(relaunched.requiresRestart)
    }

    @MainActor
    func testUnrelatedPlistChangeDoesNotCreateRestartReminder() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in
            try self.write(["redesigned_text_cursor": ["Enabled": true], "External": "keep"])
            throw CursorLagFixService.Failure.commandFailed("fixture unrelated update")
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertFalse(model.requiresRestart)
        XCTAssertNil(defaults.object(forKey: CursorLagFixModel.restartBootSessionKey))
        model.refresh()
        XCTAssertFalse(model.isEnabled)
        XCTAssertFalse(model.requiresRestart)
    }

    @MainActor
    func testCancellationPreservesAnExistingRestartReminder() async throws {
        defaults.set("boot-one", forKey: CursorLagFixModel.restartBootSessionKey)
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in
            throw CursorLagFixService.Failure.cancelled
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertEqual(defaults.object(forKey: CursorLagFixModel.restartBootSessionKey) as? String, "boot-one")
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testFailedVerificationAfterDifferentFlagWriteRequiresRestart() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            try Self.apply(.init(fileURL: request.fileURL, before: request.before, desired: .missing))
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertNil(model.status)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try service.status().setting.value, .missing)
    }

    @MainActor
    func testMalformedPlistsAndNonBooleanValuesNeverReachRunner() throws {
        var calls = 0
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in calls += 1 }
        for bytes in [Data("not a plist".utf8), Data(#"{"redesigned_text_cursor":{"Enabled":false}}"#.utf8)] {
            try bytes.write(to: fileURL)
            XCTAssertThrowsError(try service.status())
        }
        let invalidRoots: [Any] = [["redesigned_text_cursor": "wrong"],
                          ["redesigned_text_cursor": ["Enabled": 1]],
                          ["redesigned_text_cursor": ["Enabled": "false"]], ["root array"]]
        for root in invalidRoots {
            let data = try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
            try data.write(to: fileURL)
            XCTAssertThrowsError(try service.status())
        }
        XCTAssertEqual(calls, 0)
    }

    @MainActor
    func testCorruptRestorationSnapshotIsNotTreatedAsSystemDefault() throws {
        try write(["redesigned_text_cursor": ["Enabled": false]])
        defaults.set(Data("invalid snapshot".utf8), forKey: CursorLagFixService.snapshotKey)
        XCTAssertThrowsError(try makeService().status())
    }

    @MainActor
    func testFixedCommandsCheckFingerprintAndRemoveOnlyEnabled() throws {
        try write(["redesigned_text_cursor": ["Enabled": false]])
        let setting = try makeService().status().setting
        let request = CursorLagFixService.Request(fileURL: fileURL, before: setting, desired: .missing)
        let command = CursorLagFixService.shellCommand(for: request)
        XCTAssertTrue(command.contains("/usr/bin/shasum -a 256"))
        XCTAssertTrue(command.contains(try XCTUnwrap(setting.fingerprint)))
        XCTAssertTrue(command.contains("-remove redesigned_text_cursor.Enabled"))
        XCTAssertFalse(command.contains("-remove redesigned_text_cursor \""))
        XCTAssertFalse(command.contains("-bool YES"))
        XCTAssertEqual(CursorLagFixService.shellQuote("a'b$()"), "'a'\\''b$()'")
        XCTAssertEqual(CursorLagFixService.appleScriptLiteral("a\"\\\nb"), "\"a\\\"\\\\\\nb\"")
    }

    @MainActor
    func testAuthorizationScriptCompilesWithoutExecutingOrPrompting() async throws {
        let request = CursorLagFixService.Request(
            fileURL: CursorLagFixService.systemURL,
            before: .init(value: .missing, hasFlagDictionary: false, fingerprint: nil),
            desired: .disabled
        )
        let source = CursorLagFixService.authorizationScript(for: request)
        // Compile only. osacompile never evaluates the authorization command.
        let result = try await Task.detached {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".scpt")
            defer { try? FileManager.default.removeItem(at: file) }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
            process.arguments = ["-o", file.path, "-e", source]
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }.value
        XCTAssertEqual(result, 0)
    }

    @MainActor
    func testRealShellCreatesMissingFileAndRestoresMissingField() async throws {
        let nestedURL = directory.appendingPathComponent("new directory/UIKit.plist")
        let service = CursorLagFixService(fileURL: nestedURL, defaults: defaults, runner: Self.runFixtureShell)
        let enabled = try await service.setEnabled(true)
        XCTAssertTrue(enabled.changed)
        XCTAssertEqual(enabled.status.setting.value, .disabled)
        let restored = try await service.setEnabled(false)
        XCTAssertTrue(restored.changed)
        XCTAssertEqual(restored.status.setting.value, .missing)
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testRealShellPreservesSiblingsInXMLAndBinaryPlistsAtQuotedPath() async throws {
        let quotedURL = directory.appendingPathComponent("UIKit's \"quoted\" $name.plist")
        let original: [String: Any] = [
            "redesigned_text_cursor": ["Enabled": true, "Keep": "value"],
            "OtherFeature": ["Enabled": false],
            "OtherValue": 42,
        ]
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            try PropertyListSerialization.data(fromPropertyList: original, format: format, options: 0)
                .write(to: quotedURL)
            let service = CursorLagFixService(fileURL: quotedURL, defaults: defaults, runner: Self.runFixtureShell)
            _ = try await service.setEnabled(true)
            _ = try await service.setEnabled(false)
            let result = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: quotedURL), format: nil
            ) as? [String: Any])
            XCTAssertEqual(NSDictionary(dictionary: result), NSDictionary(dictionary: original))
        }
    }

    @MainActor
    func testRealShellRejectsChangesMadeWhileAuthorizationWouldBePending() throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        let before = try makeService().status().setting
        try write(["redesigned_text_cursor": ["Enabled": true], "ExternalChange": "keep"])
        let bytes = try Data(contentsOf: fileURL)
        XCTAssertThrowsError(try Self.runFixtureShell(.init(fileURL: fileURL, before: before, desired: .disabled)))
        XCTAssertEqual(try Data(contentsOf: fileURL), bytes)
    }

    @MainActor
    func testConflictThenRetryRestoresTheValueBeforeTheSuccessfulAttempt() async throws {
        var firstAttempt = true
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            if firstAttempt {
                firstAttempt = false
                try self.write(["redesigned_text_cursor": ["Enabled": true], "External": "keep"])
            }
            try Self.runFixtureShell(request)
        }
        do {
            _ = try await service.setEnabled(true)
            XCTFail("Expected a pre-write conflict")
        } catch let error as CursorLagFixService.Failure {
            guard case .rejectedBeforeWrite = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
        XCTAssertEqual(try service.status().setting.value, .enabled)

        _ = try await service.setEnabled(true)
        _ = try await service.setEnabled(false)
        XCTAssertEqual(try service.status().setting.value, .enabled)
        XCTAssertEqual(try read()["External"] as? String, "keep")
        XCTAssertNil(defaults.object(forKey: CursorLagFixService.snapshotKey))
    }

    @MainActor
    func testCancelledRestorePreservesAnExistingRestorationSnapshot() async throws {
        try write(["redesigned_text_cursor": ["Enabled": true]])
        _ = try await makeService().setEnabled(true)
        let originalSnapshot = defaults.object(forKey: CursorLagFixService.snapshotKey) as? Data
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { _ in
            throw CursorLagFixService.Failure.cancelled
        }
        do {
            _ = try await service.setEnabled(false)
            XCTFail("Expected cancellation")
        } catch {}
        XCTAssertEqual(defaults.object(forKey: CursorLagFixService.snapshotKey) as? Data, originalSnapshot)
        XCTAssertEqual(try service.status().setting.value, .disabled)
    }

    @MainActor
    func testAuthorizationResponseDistinguishesKnownRejectionFromUncertainFailure() {
        XCTAssertThrowsError(try CursorLagFixService.validateAuthorizationResult(
            exitStatus: 0, output: "INPUTFLOW_REJECTED:file changed"
        )) { error in
            guard case CursorLagFixService.Failure.rejectedBeforeWrite = error else {
                return XCTFail("Expected pre-write rejection")
            }
        }
        XCTAssertThrowsError(try CursorLagFixService.validateAuthorizationResult(
            exitStatus: 1, output: "INPUTFLOW_REJECTED:file changed"
        )) { error in
            guard case CursorLagFixService.Failure.commandFailed = error else {
                return XCTFail("A failed osascript invocation must remain uncertain")
            }
        }
    }

    @MainActor
    func testMissingBootIDAcquiresBaselineBeforeClearingReminder() {
        defaults.set("unknown", forKey: CursorLagFixModel.restartBootSessionKey)
        var identifier: String?
        let model = CursorLagFixModel(service: makeService(), defaults: defaults,
                                      bootSessionIdentifier: { identifier })
        XCTAssertTrue(model.requiresRestart)
        identifier = "one"
        model.refresh()
        XCTAssertTrue(model.requiresRestart)
        XCTAssertEqual(defaults.string(forKey: CursorLagFixModel.restartBootSessionKey), "one")
        model.refresh()
        XCTAssertTrue(model.requiresRestart)
        identifier = "two"
        model.refresh()
        XCTAssertFalse(model.requiresRestart)
    }

    @MainActor
    func testRestartReminderSurvivesModelRecreationButClearsOnAnotherBoot() async throws {
        let model = CursorLagFixModel(service: makeService(), defaults: defaults,
                                      bootSessionIdentifier: { "boot-one" })
        model.refresh()
        await model.setEnabled(true)
        XCTAssertTrue(model.requiresRestart)

        let recreated = CursorLagFixModel(service: makeService(), defaults: defaults,
                                          bootSessionIdentifier: { "boot-one" })
        XCTAssertTrue(recreated.requiresRestart)
        let afterReboot = CursorLagFixModel(service: makeService(), defaults: defaults,
                                           bootSessionIdentifier: { "boot-two" })
        XCTAssertFalse(afterReboot.requiresRestart)
        XCTAssertNil(defaults.object(forKey: CursorLagFixModel.restartBootSessionKey))
        // Restart bookkeeping never changes the user's chosen feature flag.
        XCTAssertEqual(try makeService().status().setting.value, .disabled)
    }

    @MainActor
    func testPendingOperationRejectsReentryAndRefreshOnSharedModel() async throws {
        let started = expectation(description: "Injected request started")
        var resume: CheckedContinuation<Void, Never>?
        var calls = 0
        let service = CursorLagFixService(fileURL: fileURL, defaults: defaults) { request in
            calls += 1
            await withCheckedContinuation { continuation in
                resume = continuation
                started.fulfill()
            }
            try Self.apply(request)
        }
        let model = CursorLagFixModel(service: service, defaults: defaults,
                                      bootSessionIdentifier: { "test-boot" })
        model.refresh()
        let pending = Task { await model.setEnabled(true) }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(model.isBusy)
        model.refresh()
        await model.setEnabled(false)
        XCTAssertEqual(calls, 1)
        resume?.resume()
        await pending.value
        XCTAssertTrue(model.isEnabled)
        XCTAssertTrue(model.requiresRestart)
        XCTAssertFalse(model.isBusy)
    }

    @MainActor
    private func makeService() -> CursorLagFixService {
        CursorLagFixService(fileURL: fileURL, defaults: defaults, runner: Self.apply)
    }

    private func write(_ dictionary: [String: Any]) throws {
        try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
            .write(to: fileURL)
    }

    private func read() throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: fileURL), format: nil)
            as? [String: Any])
    }

    @MainActor
    private static func apply(_ request: CursorLagFixService.Request) throws {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: request.fileURL.path) {
            root = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: Data(contentsOf: request.fileURL), format: nil
            ) as? [String: Any])
        }
        var flag = root["redesigned_text_cursor"] as? [String: Any] ?? [:]
        switch request.desired {
        case .missing: flag.removeValue(forKey: "Enabled")
        case .enabled: flag["Enabled"] = true
        case .disabled: flag["Enabled"] = false
        }
        root["redesigned_text_cursor"] = flag
        try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
            .write(to: request.fileURL)
    }

    @MainActor
    private static func runFixtureShell(_ request: CursorLagFixService.Request) throws {
        // This runner never invokes osascript or administrator authorization.
        precondition(request.fileURL.path.contains("inputflow-cursor-tests-"))
        precondition(request.fileURL != CursorLagFixService.systemURL)
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", CursorLagFixService.shellCommand(for: request)]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        if process.terminationStatus == 64 || process.terminationStatus == 65 {
            throw CursorLagFixService.Failure.rejectedBeforeWrite(output)
        }
        if process.terminationStatus != 0 { throw CursorLagFixService.Failure.commandFailed(output) }
    }
}

/// Implements only the preference operations the service uses; tests never write
/// a real preferences domain or leave empty suite files behind.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    init(testName: String) { super.init(suiteName: testName)! }
    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values.removeValue(forKey: defaultName) }
}
