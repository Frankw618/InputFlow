import Combine
import CoreData
import XCTest
@testable import Input_Source_Pro

final class SettingsBackupTests: XCTestCase {
    func testEncodedBackupCanBeReadByTheSharedImportBoundary() throws {
        let backup = try decode(Self.fixture)
        let data = try backup.verifiedExport().data
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)

        let restored = try SettingsBackup.decode(from: SettingsBackup.readData(from: url))
        XCTAssertEqual(restored.schemaVersion, 2)
        XCTAssertEqual(restored.appRules.first?.bundleId, backup.appRules.first?.bundleId)
        XCTAssertEqual(restored.browserRules.first?.inputSourceId, backup.browserRules.first?.inputSourceId)
    }

    private func boundaryBackup(bytes: Int, login: Bool, compact: Bool) throws -> SettingsBackup {
        var preferences = SettingsBackupPreferences()
        preferences.isLaunchAtLogin = login
        preferences.isRestorePreviouslyUsedInputSource = true
        preferences.systemWideDefaultKeyboardId = "US"
        preferences.browserAddressDefaultKeyboardId = "US"
        preferences.enabledBrowsers = [.Safari]
        func make(_ count: Int) throws -> SettingsBackup {
            let rule = try JSONDecoder().decode(SettingsBackupBrowserRule.self, from:
                JSONSerialization.data(withJSONObject: [
                    "typeValue": 1, "value": "example.com", "disabled": false,
                    "sample": String(repeating: "x", count: count),
                ])
            )
            return SettingsBackup(app: .current, preferences: preferences, appRules: [], browserRules: [rule])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if !compact { encoder.outputFormatting.insert(.prettyPrinted) }
        return try make(bytes - encoder.encode(make(0)).count)
    }

    func testMaximumPrettyExportRestoresEvenIfLoginStateChanges() throws {
        for login in [true, false] {
            let backup = try boundaryBackup(bytes: SettingsBackup.maximumFileSize, login: login, compact: false)
            // Exercise an incoming file before the exporter chooses its representation.
            let pretty = JSONEncoder()
            pretty.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let original = try pretty.encode(backup)
            XCTAssertEqual(original.count, SettingsBackup.maximumFileSize)
            let preparedInput = try PreparedSettingsImport(SettingsBackup.decode(from: original), over: backup.preferences)
            XCTAssertEqual(preparedInput.backup.preferences.isLaunchAtLogin, login)
            let export = try backup.verifiedExport()
            let decoded = try SettingsBackup.decode(from: export.data)
            XCTAssertEqual(decoded.preferences, backup.preferences)
            XCTAssertTrue(decoded.browserRules == backup.browserRules)
            var current = backup.preferences
            current.isLaunchAtLogin = !login
            let prepared = try PreparedSettingsImport(decoded, over: current)
            XCTAssertEqual(prepared.backup.preferences.isLaunchAtLogin, login)
            let afterFailure = SettingsBackup(app: .current, preferences: current, appRules: [],
                                              browserRules: prepared.backup.browserRules)
            XCTAssertLessThanOrEqual(try afterFailure.verifiedExport().data.count, SettingsBackup.maximumFileSize)
        }
    }

    func testCompactLimitIncludesTheLongestLoginSpellingForExportsAndRecovery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for login in [true, false] {
            let capacity = SettingsBackup.maximumFileSize - (login ? 1 : 0)
            let value = try boundaryBackup(bytes: capacity, login: login, compact: true)
            let export = try value.verifiedExport()
            XCTAssertEqual(export.data.count, capacity)
            let recovery = try RecoveryBackupStore(directory: directory).save(export, now: Date()).url
            let decoded = try SettingsBackup.decode(from: SettingsBackup.readData(from: recovery))
            let restored = try PreparedSettingsImport(decoded, over: value.preferences).backup
            XCTAssertTrue(restored.browserRules == value.browserRules)
            XCTAssertEqual(restored.preferences, value.preferences)
            let overflow = try boundaryBackup(bytes: capacity + 1, login: login, compact: true)
            XCTAssertThrowsError(try overflow.verifiedExport()) { error in
                guard case SettingsBackupError.fileTooLarge = error else { return XCTFail("\(error)") }
            }
            XCTAssertThrowsError(try PreparedSettingsImport(overflow, over: value.preferences)) { error in
                guard case SettingsBackupError.fileTooLarge = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testEncodedBackupRejectsOversizedOutput() throws {
        let ruleData = try JSONSerialization.data(withJSONObject: [
            "typeValue": 1, "value": "example.com", "disabled": false,
            "sample": String(repeating: "x", count: SettingsBackup.maximumFileSize),
        ])
        let rule = try JSONDecoder().decode(SettingsBackupBrowserRule.self, from: ruleData)
        let backup = SettingsBackup(app: .current, preferences: SettingsBackupPreferences(), appRules: [], browserRules: [rule])

        XCTAssertThrowsError(try backup.verifiedExport().data) { error in
            guard case SettingsBackupError.fileTooLarge = error else {
                return XCTFail("Expected oversized exports to fail, got \(error)")
            }
        }
    }

    func testEncodedBackupRejectsRulesThatCouldNotBeRestored() throws {
        let invalid = try JSONDecoder().decode(
            SettingsBackupBrowserRule.self,
            from: Data(#"{"typeValue":1,"value":"https://not-a-domain","disabled":false}"#.utf8)
        )
        let backup = SettingsBackup(app: .current, preferences: SettingsBackupPreferences(), appRules: [], browserRules: [invalid])
        XCTAssertThrowsError(try backup.verifiedExport().data)
    }

    @MainActor
    func testSameSecondRuleOrderAndPreciseDatesSurviveExportAndImport() throws {
        let source = try makeContext()
        let early = Date(timeIntervalSinceReferenceDate: 1_000_000.125)
        let later = Date(timeIntervalSinceReferenceDate: 1_000_000.250)
        let app = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: source) as! AppRule
        app.bundleId = "com.example.Fixture"
        app.bundleName = "Fixture"
        app.createdAt = early
        app.url = URL(fileURLWithPath: "/Applications/Fixture.app")
        let first = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: source) as! BrowserRule
        first.createdAt = early
        first.type = .domain
        first.value = "sub.example.com"
        first.inputSourceId = "first"
        let second = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: source) as! BrowserRule
        second.createdAt = later
        second.type = .domainSuffix
        second.value = "example.com"
        second.inputSourceId = "second"
        let url = URL(string: "https://sub.example.com/page")!
        XCTAssertEqual(BrowserRule.firstEnabledRule(matching: url, in: [first, second])?.inputSourceId, "first")

        let backup = SettingsBackup(
            app: .current, preferences: SettingsBackupPreferences(),
            appRules: [SettingsBackupAppRule(app)],
            browserRules: [SettingsBackupBrowserRule(first), SettingsBackupBrowserRule(second)]
        )
        let restored = try SettingsBackup.decode(from: backup.verifiedExport().data)
        XCTAssertEqual(restored.appRules.first?.createdAt, early)
        XCTAssertEqual(restored.browserRules.map(\.createdAt), [early, later])
        let destination = try makeContext()
        try PreparedSettingsImport(restored, over: .init()).replaceRules(in: destination)
        let importedRules = try destination.fetch(BrowserRule.fetchRequest())
        XCTAssertEqual(BrowserRule.firstEnabledRule(matching: url, in: importedRules)?.inputSourceId, "first")
    }

    func testOneExactTimestampPerRulePreservesSubsecondOrder() throws {
        let original = try decode(Self.fixture)
        let data = try original.verifiedExport().data
        let roundTrip = try SettingsBackup.decode(from: data)
        XCTAssertEqual(roundTrip, original)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for collection in ["appRules", "browserRules"] {
            let rule = try XCTUnwrap((json[collection] as? [[String: Any]])?.first)
            XCTAssertEqual(rule["createdAt"] as? Double, 1_000_000.125)
            XCTAssertNil(rule["createdAtTimeIntervalSinceReferenceDate"])
        }
    }

    func testMalformedPreciseDatesAreRejectedForBothRuleKinds() throws {
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.fixture.utf8)) as? [String: Any])
        let precisionKey = "createdAt"
        let invalidValues: [Any] = ["not a number", ["bad"], true]
        for collection in ["appRules", "browserRules"] {
            for invalid in invalidValues {
                var json = original
                var records = try XCTUnwrap(json[collection] as? [[String: Any]])
                records[0][precisionKey] = invalid
                json[collection] = records
                XCTAssertThrowsError(try SettingsBackup.decode(from: JSONSerialization.data(withJSONObject: json)))
            }

            var json = original
            var records = try XCTUnwrap(json[collection] as? [[String: Any]])
            records[0].removeValue(forKey: "createdAt")
            json[collection] = records
            let bytes = try JSONSerialization.data(withJSONObject: json)
            if collection == "appRules" {
                XCTAssertThrowsError(try SettingsBackup.decode(from: bytes))
            } else {
                XCTAssertNil(try SettingsBackup.decode(from: bytes).browserRules.first?.createdAt)
            }
        }
    }

    func testNonfinitePreciseDatesAreRejectedEvenWithPermissiveFloatDecoder() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.fixture.utf8)) as? [String: Any])
        var records = try XCTUnwrap(json["browserRules"] as? [[String: Any]])
        records[0]["createdAt"] = "NaN"
        json["browserRules"] = records
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        XCTAssertThrowsError(try decoder.decode(SettingsBackup.self, from: JSONSerialization.data(withJSONObject: json)))
    }

    func testBackupReaderPreservesRegularFileBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data(Self.fixture.utf8)
        try data.write(to: url)
        XCTAssertEqual(try SettingsBackup.readData(from: url), data)
    }

    func testBackupReaderRejectsDirectoryDeviceAndNetworkURL() {
        for url in [FileManager.default.temporaryDirectory, URL(fileURLWithPath: "/dev/null"),
                    URL(string: "https://example.invalid/settings.json")!] {
            XCTAssertThrowsError(try SettingsBackup.readData(from: url)) { error in
                guard case SettingsBackupError.invalidFile = error else {
                    return XCTFail("Expected a non-regular-file rejection, got \(error)")
                }
            }
        }
    }

    func testBackupReaderRejectsOversizedFileBeforeDecoding() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(Self.fixture.utf8).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(SettingsBackup.maximumFileSize + 1))
        try handle.close()

        XCTAssertThrowsError(try SettingsBackup.readData(from: url))
    }

    func testExportContainsOnlyCurrentSettingsAndRuleCollections() throws {
        let original = try decode(Self.fixture)
        let data = try original.verifiedExport().data
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["schemaVersion", "app", "exportedAt", "preferences", "appRules", "browserRules"])
        let preferences = try XCTUnwrap(json["preferences"] as? [String: Any])
        XCTAssertNil(preferences["isEnhancedModeEnabled"])
        XCTAssertNil(preferences["isMenuBarIconHidden"])
        XCTAssertEqual(preferences["enabledBrowsers"] as? [String], [Browser.Safari.rawValue])
        let app = try XCTUnwrap((json["appRules"] as? [[String: Any]])?.first)
        for key in ["hideIndicator", "forceEnglishPunctuation", "functionKeyModeRaw", "keyboardRestoreStrategy", "removed"] {
            XCTAssertNil(app[key])
        }
        XCTAssertEqual(try SettingsBackup.decode(from: data), original)
    }

    func testUnsupportedSchemaFailsBeforeImport() throws {
        for version in [1, 3] {
            XCTAssertThrowsError(try decode("{\"schemaVersion\":\(version)}")) { error in
                guard case SettingsBackupError.unsupportedSchemaVersion(let actual) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(actual, version)
            }
        }
    }

    func testCurrentSettingsLeaveRetiredModeAndLocalPresentationAlone() throws {
        let name = "InputFlow.PermissionTests." + UUID().uuidString
        let isolated = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { isolated.removePersistentDomain(forName: name) }
        isolated.set(false, forKey: "isDetectSpotlightLikeApp")
        var preferences = Preferences(defaults: isolated)
        preferences.isMenuBarIconHidden = true
        preferences[.Chrome] = true
        let current = SettingsBackupPreferences(preferences, launchAtLogin: false)
        let prepared = try PreparedSettingsImport(decode(Self.fixture), over: current)
        prepared.backup.preferences.apply(to: &preferences)
        let exported = SettingsBackupPreferences(preferences, launchAtLogin: false)
        XCTAssertEqual(exported.enabledBrowsers, [.Safari])
        XCTAssertEqual(exported.systemWideDefaultKeyboardId, "com.apple.keylayout.ABC")
        XCTAssertFalse(isolated.bool(forKey: "isDetectSpotlightLikeApp"))
        XCTAssertTrue(preferences.isMenuBarIconHidden)
        XCTAssertFalse(preferences[.Chrome])
        XCTAssertNil(isolated.object(forKey: "isLaunchAtLogin"))
    }

    @MainActor
    func testPersonalPreferencesAndSeventyRulesRoundTripOnAnIsolatedStore() throws {
        let suite = "InputFlow.RoundTripTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permission = PermissionsVM(check: { true }, refreshEvents: Empty().eraseToAnyPublisher())
        let vm = PreferencesVM(permissionsVM: permission, preferences: Preferences(defaults: defaults)) { container in
            try container.persistentStoreCoordinator.addPersistentStore(ofType: NSInMemoryStoreType,
                configurationName: nil, at: nil)
        }
        XCTAssertNil(vm.startupError)
        vm.update {
            $0.isMenuBarIconHidden = true
            $0.isRestorePreviouslyUsedInputSource = true
            $0.systemWideDefaultKeyboardId = "com.apple.keylayout.US"
            $0.browserAddressDefaultKeyboardId = "com.apple.keylayout.US"
            $0[.Safari] = true
            $0[.Chrome] = false
        }
        let context = vm.container.viewContext
        let pinyin = "com.apple.inputmethod.SCIM.ITABC"
        let sources = ["com.apple.keylayout.US", pinyin, "\(pinyin)::\(pinyin)"]
        for i in 0..<26 {
            let app = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
            app.bundleId = i == 0 ? "com.apple.campo" : "com.example.App\(i)"
            app.bundleName = "App \(i)"
            app.createdAt = Date(timeIntervalSinceReferenceDate: 1_000_000 + Double(i) / 100)
            app.doNotRestoreKeyboard = i.isMultiple(of: 2)
            app.doRestoreKeyboard = !app.doNotRestoreKeyboard
            app.inputSourceId = sources[i % sources.count]
            app.url = URL(fileURLWithPath: "/Applications/App \(i).app")
        }
        for i in 0..<44 {
            let web = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
            web.type = .domain
            web.value = "page-\(i).example.com"
            web.createdAt = Date(timeIntervalSinceReferenceDate: 1_000_000 + Double(i) / 100)
            web.sample = i < 2 ? "chrome://page-\(i).example.com" : "https://page-\(i).example.com"
            web.inputSourceId = sources[i % sources.count]
            web.disabled = i.isMultiple(of: 4)
            web.keyboardRestoreStrategyRaw = i.isMultiple(of: 3) ? KeyboardRestoreStrategy.UseDefaultKeyboardInstead.rawValue : nil
        }
        try context.save()
        XCTAssertThrowsError(try vm.makeSettingsBackup(loginStatus: .unavailable))
        let original = try vm.makeSettingsBackup(loginStatus: .enabled)
        XCTAssertEqual(original.appRules.count, 26)
        XCTAssertEqual(original.browserRules.count, 44)
        for cycle in 1...3 {
            let file = try vm.makeSettingsBackup(loginStatus: .enabled).verifiedExport()
            let decoded = try SettingsBackup.decode(from: file.data)
            vm.update { $0[.Chrome] = true; $0[.Safari] = false }
            let current = SettingsBackupPreferences(vm.preferences, launchAtLogin: false)
            try vm.importSettingsBackup(PreparedSettingsImport(decoded, over: current))
            let reexport = try vm.makeSettingsBackup(loginStatus: .enabled)
            XCTAssertEqual(reexport.preferences, original.preferences)
            XCTAssertEqual(reexport.appRules, original.appRules)
            XCTAssertEqual(reexport.browserRules, original.browserRules)
            XCTAssertTrue(vm.preferences.isMenuBarIconHidden)
            XCTAssertFalse(vm.preferences[.Chrome])
            XCTAssertTrue(vm.preferences[.Safari])
            XCTAssertEqual(vm.runtimeRuleChangeNotifier.version, cycle)
            XCTAssertFalse(context.hasChanges)
        }
    }

    func testMalformedActiveSettingStillFailsValidation() {
        for invalid in [#""invalid""#, #"["unknown.browser"]"#, #"["com.apple.Safari","com.apple.Safari"]"#] {
            let json = Self.fixture.replacingOccurrences(of: #"["com.apple.Safari"]"#, with: invalid)
            XCTAssertThrowsError(try decode(json))
        }
    }

    @MainActor
    func testImportReplacesRulesButPreservesRetiredStoreRecords() throws {
        let context = try makeContext()
        let oldRule = NSEntityDescription.insertNewObject(
            forEntityName: "AppRule",
            into: context
        ) as! AppRule
        oldRule.bundleId = "com.example.Old"
        oldRule.bundleName = "Old"
        oldRule.createdAt = Date()
        oldRule.url = URL(fileURLWithPath: "/Applications/Old.app")
        let colors = NSEntityDescription.insertNewObject(
            forEntityName: "KeyboardConfig",
            into: context
        ) as! KeyboardConfig
        colors.id = "legacy-input-source"
        colors.bgColorHex = "#123456"
        let shortcuts = NSEntityDescription.insertNewObject(
            forEntityName: "HotKeyGroup",
            into: context
        ) as! HotKeyGroup
        shortcuts.id = "legacy-group"
        shortcuts.inputSourceIds = "legacy-source"
        try context.save()
        let colorsID = colors.objectID
        let shortcutsID = shortcuts.objectID

        try PreparedSettingsImport(decode(Self.fixture), over: .init()).replaceRules(in: context)

        let appRules = try context.fetch(AppRule.fetchRequest())
        let browserRules = try context.fetch(BrowserRule.fetchRequest())
        XCTAssertEqual(appRules.count, 1)
        XCTAssertEqual(appRules.first?.bundleId, "com.example.Editor")
        XCTAssertEqual(appRules.first?.inputSourceId, "com.apple.keylayout.ABC")
        XCTAssertEqual(appRules.first?.doRestoreKeyboard, true)
        XCTAssertEqual(appRules.first?.forceEnglishPunctuation, false)
        XCTAssertNil(appRules.first?.functionKeyModeRaw)
        XCTAssertEqual(appRules.first?.hideIndicator, false)
        XCTAssertEqual(browserRules.count, 1)
        XCTAssertEqual(browserRules.first?.type, .domainSuffix)
        XCTAssertEqual(browserRules.first?.value, "example.com")
        XCTAssertEqual(browserRules.first?.hideIndicator, false)
        XCTAssertEqual(try context.fetch(KeyboardConfig.fetchRequest()).map(\.objectID), [colorsID])
        XCTAssertEqual(try context.fetch(HotKeyGroup.fetchRequest()).map(\.objectID), [shortcutsID])
        XCTAssertEqual(colors.bgColorHex, "#123456")
        XCTAssertEqual(shortcuts.inputSourceIds, "legacy-source")
    }

    @MainActor
    func testInvalidImportIsRejectedBeforeExistingRulesAreChanged() throws {
        let context = try makeContext()
        let existing = NSEntityDescription.insertNewObject(
            forEntityName: "AppRule",
            into: context
        ) as! AppRule
        existing.bundleId = "com.example.Existing"
        existing.bundleName = "Existing"
        existing.createdAt = Date()
        existing.url = URL(fileURLWithPath: "/Applications/Existing.app")
        existing.inputSourceId = "com.apple.keylayout.US"
        try context.save()
        let existingID = existing.objectID
        XCTAssertThrowsError(try decode(Self.envelope(apps: "{}")))

        let remaining = try context.fetch(AppRule.fetchRequest())
        XCTAssertEqual(remaining.map(\.objectID), [existingID])
        XCTAssertEqual(remaining.first?.inputSourceId, "com.apple.keylayout.US")
    }

    func testInvalidBrowserRecordsAreRejectedBeforeImport() {
        for record in [
            #"{"typeValue":2}"#,
            #"{"typeValue":2,"value":"["}"#,
            #"{"typeValue":99,"value":"example.com"}"#,
            #"{"typeValue":1,"value":"https://example.com/path"}"#,
            #"{"typeValue":1,"value":"example.com","keyboardRestoreStrategyRaw":"unknown"}"#,
        ] {
            let withFlag = record.replacingOccurrences(of: #"{"typeValue""#, with: #"{"disabled":false,"typeValue""#)
            XCTAssertThrowsError(try decode(Self.envelope(browsers: withFlag)), record)
        }
    }

    func testDuplicateBrowserMatchesAreRejectedAfterNormalization() {
        let rules = #"{"disabled":false,"typeValue":1,"value":"Example.com"},{"disabled":false,"typeValue":1,"value":" example.com. "}"#
        XCTAssertThrowsError(try decode(Self.envelope(browsers: rules))) { error in
            guard case RuleValidationError.duplicateBrowserRule = error else { return XCTFail("\(error)") }
        }
    }

    private static func envelope(apps: String = "", browsers: String = "") -> String {
        """
        {"schemaVersion":2,"app":{"shortVersion":"1.0.5","buildVersion":20},
        "exportedAt":"2026-01-01T00:00:00Z","preferences":{},"appRules":[\(apps)],"browserRules":[\(browsers)]}
        """
    }

    private func decode(_ json: String) throws -> SettingsBackup {
        try SettingsBackup.decode(from: Data(json.utf8))
    }

    @MainActor
    private func makeContext() throws -> NSManagedObjectContext {
        let modelURL = try XCTUnwrap([Bundle.main, Bundle(for: AppRule.self)].lazy.compactMap {
            $0.url(forResource: "Main", withExtension: "momd")
        }.first)
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(
            ofType: NSInMemoryStoreType,
            configurationName: nil,
            at: nil,
            options: nil
        )
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }

    private static let fixture = #"""
    {
      "schemaVersion": 2,
      "app": {"shortVersion":"1.0.5","buildVersion":20},
      "exportedAt": "2026-01-01T00:00:00Z",
      "preferences": {
        "enabledBrowsers": ["com.apple.Safari"],
        "isRestorePreviouslyUsedInputSource": true,
        "systemWideDefaultKeyboardId": "com.apple.keylayout.ABC",
        "browserAddressDefaultKeyboardId": "com.apple.keylayout.US"
      },
      "appRules": [{
        "bundleId": "com.example.Editor",
        "bundleName": "Editor",
        "createdAt": 1000000.125,
        "url": "file:///Applications/Editor.app",
        "inputSourceId": "com.apple.keylayout.ABC",
        "doRestoreKeyboard": true,
        "doNotRestoreKeyboard": false
      }],
      "browserRules": [{
        "createdAt": 1000000.125,
        "disabled": false,
        "typeValue": 0,
        "value": "example.com",
        "sample": "https://example.com/page",
        "inputSourceId": "com.apple.keylayout.US",
        "keyboardRestoreStrategyRaw": "UseDefaultKeyboardInstead"
      }]
    }
    """#
}
