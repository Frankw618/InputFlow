import CoreData
import XCTest
@testable import Input_Source_Pro

final class SettingsBackupTests: XCTestCase {
    func testEncodedBackupCanBeReadByTheSharedImportBoundary() throws {
        let backup = try decode(Self.legacyBackup)
        let data = try backup.verifiedExport().data
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        try data.write(to: url)

        let restored = try SettingsBackup.decode(from: SettingsBackup.readData(from: url))
        XCTAssertEqual(restored.schemaVersion, 1)
        XCTAssertEqual(restored.appRules.first?.bundleId, backup.appRules.first?.bundleId)
        XCTAssertEqual(restored.browserRules.first?.inputSourceId, backup.browserRules.first?.inputSourceId)
    }

    func testEncodedBackupRejectsOversizedOutput() throws {
        let ruleData = try JSONSerialization.data(withJSONObject: [
            "typeValue": 1, "value": "example.com",
            "sample": String(repeating: "x", count: SettingsBackup.maximumFileSize),
        ])
        let rule = try JSONDecoder().decode(SettingsBackupBrowserRule.self, from: ruleData)
        let backup = SettingsBackup(app: .unknown, preferences: SettingsBackupPreferences(), appRules: [], browserRules: [rule])

        XCTAssertThrowsError(try backup.verifiedExport().data) { error in
            guard case SettingsBackupError.fileTooLarge = error else {
                return XCTFail("Expected oversized exports to fail, got \(error)")
            }
        }
    }

    func testEncodedBackupRejectsRulesThatCouldNotBeRestored() throws {
        let invalid = try JSONDecoder().decode(
            SettingsBackupBrowserRule.self,
            from: Data(#"{"typeValue":1,"value":"https://not-a-domain"}"#.utf8)
        )
        let backup = SettingsBackup(app: .unknown, preferences: SettingsBackupPreferences(), appRules: [], browserRules: [invalid])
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
            app: .unknown, preferences: SettingsBackupPreferences(),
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

    func testPreciseDatesKeepTraditionalISO8601FieldsReadableByVersionOneReaders() throws {
        let original = try decode(Self.legacyBackup)
        let baseDate = try XCTUnwrap(original.appRules.first?.createdAt)
        var sourceJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.legacyBackup.utf8)) as? [String: Any])
        for collection in ["appRules", "browserRules"] {
            var records = try XCTUnwrap(sourceJSON[collection] as? [[String: Any]])
            records[0]["createdAtTimeIntervalSinceReferenceDate"] = baseDate.timeIntervalSinceReferenceDate + 0.125
            sourceJSON[collection] = records
        }
        let backup = try SettingsBackup.decode(from: JSONSerialization.data(withJSONObject: sourceJSON))
        let data = try backup.verifiedExport().data
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .iso8601
        let legacy = try legacyDecoder.decode(LegacyDateEnvelope.self, from: data)
        XCTAssertEqual(legacy.schemaVersion, 1)
        XCTAssertEqual(legacy.appRules.first?.createdAt, original.appRules.first?.createdAt)
        XCTAssertEqual(legacy.browserRules.first?.createdAt, original.browserRules.first?.createdAt)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let appRules = try XCTUnwrap(json["appRules"] as? [[String: Any]])
        let browserRules = try XCTUnwrap(json["browserRules"] as? [[String: Any]])
        for record in [try XCTUnwrap(appRules.first), try XCTUnwrap(browserRules.first)] {
            XCTAssertNotNil(record["createdAt"] as? String)
            XCTAssertNotNil(record["createdAtTimeIntervalSinceReferenceDate"] as? NSNumber)
        }
    }

    func testMalformedPreciseDatesAreRejectedForBothRuleKinds() throws {
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.legacyBackup.utf8)) as? [String: Any])
        let precisionKey = "createdAtTimeIntervalSinceReferenceDate"
        let invalidValues: [Any] = ["not a number", 0.0, true]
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
            records[0][precisionKey] = 1_000_000.125
            json[collection] = records
            XCTAssertThrowsError(try SettingsBackup.decode(from: JSONSerialization.data(withJSONObject: json)))
        }
    }

    func testNonfinitePreciseDatesAreRejectedEvenWithPermissiveFloatDecoder() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Self.legacyBackup.utf8)) as? [String: Any])
        var records = try XCTUnwrap(json["browserRules"] as? [[String: Any]])
        records[0]["createdAtTimeIntervalSinceReferenceDate"] = "NaN"
        json["browserRules"] = records
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        XCTAssertThrowsError(try decoder.decode(SettingsBackup.self, from: JSONSerialization.data(withJSONObject: json)))
    }

    func testBackupReaderPreservesRegularFileBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = Data(Self.legacyBackup.utf8)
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
        try Data(Self.legacyBackup.utf8).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(SettingsBackup.maximumFileSize + 1))
        try handle.close()

        XCTAssertThrowsError(try SettingsBackup.readData(from: url))
    }

    func testLegacyBackupIgnoresRetiredFieldsAndMalformedCollections() throws {
        let backup = try decode(Self.legacyBackup)

        XCTAssertEqual(backup.schemaVersion, 1)
        XCTAssertEqual(backup.preferences.systemWideDefaultKeyboardId, "com.apple.keylayout.ABC")
        XCTAssertEqual(backup.preferences.browserAddressDefaultKeyboardId, "com.apple.keylayout.US")
        XCTAssertEqual(backup.preferences.isEnhancedModeEnabled, true)
        XCTAssertEqual(backup.preferences.isEnableURLSwitchForSafari, true)
        XCTAssertEqual(backup.preferences.isRestorePreviouslyUsedInputSource, true)
        XCTAssertEqual(backup.appRules.first?.bundleId, "com.example.Editor")
        XCTAssertEqual(backup.appRules.first?.doRestoreKeyboard, true)
        XCTAssertEqual(backup.appRules.first?.doNotRestoreKeyboard, false)
        XCTAssertEqual(backup.browserRules.first?.typeValue, BrowserRuleType.domainSuffix.rawValue)
        XCTAssertEqual(backup.browserRules.first?.value, "example.com")
    }

    func testExportPreservesSwitchingRulesAndWritesEmptyLegacyCollections() throws {
        let backup = try decode(Self.legacyBackup)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(backup)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let preferences = try XCTUnwrap(json["preferences"] as? [String: Any])
        let appRules = try XCTUnwrap(json["appRules"] as? [[String: Any]])
        let browserRules = try XCTUnwrap(json["browserRules"] as? [[String: Any]])

        XCTAssertEqual((json["keyboardConfigs"] as? [Any])?.count, 0)
        XCTAssertEqual((json["hotKeyGroups"] as? [Any])?.count, 0)
        XCTAssertEqual((json["keyboardShortcuts"] as? [String: Any])?.count, 0)
        for key in ["indicatorInfo", "indicatorPosition", "isEnableAlwaysOnIndicator",
                    "shortcutTriggerMode", "isFunctionKeysEnabled", "isShowIconInMenuBar",
                    "isCJKVFixEnabled", "cJKVFixStrategy"] {
            XCTAssertNil(preferences[key], key)
        }
        for key in ["hideIndicator", "forceEnglishPunctuation", "functionKeyModeRaw"] {
            XCTAssertNil(appRules.first?[key], key)
        }
        XCTAssertNil(browserRules.first?["hideIndicator"])

        let roundTrip = try decode(String(decoding: data, as: UTF8.self))
        XCTAssertEqual(roundTrip.appRules.count, backup.appRules.count)
        XCTAssertEqual(roundTrip.browserRules.count, backup.browserRules.count)
        XCTAssertEqual(roundTrip.appRules.first?.inputSourceId, backup.appRules.first?.inputSourceId)
        XCTAssertEqual(roundTrip.appRules.first?.doRestoreKeyboard, true)
        XCTAssertEqual(roundTrip.browserRules.first?.keyboardRestoreStrategyRaw,
                       KeyboardRestoreStrategy.UseDefaultKeyboardInstead.rawValue)
        XCTAssertEqual(roundTrip.browserRules.first?.typeValue, BrowserRuleType.domainSuffix.rawValue)
    }

    func testUnsupportedSchemaFailsBeforeImport() {
        XCTAssertThrowsError(try decode(#"{"schemaVersion": 2}"#)) { error in
            guard case SettingsBackupError.unsupportedSchemaVersion(2) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testMalformedActiveSettingStillFailsValidation() {
        let invalid = Self.legacyBackup.replacingOccurrences(
            of: #""isEnhancedModeEnabled": true"#,
            with: #""isEnhancedModeEnabled": "invalid""#
        )
        XCTAssertThrowsError(try decode(invalid))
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

        try PreparedSettingsImport(decode(Self.legacyBackup), over: .init()).replaceRules(in: context)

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
        XCTAssertThrowsError(try decode(#"{"schemaVersion":1,"preferences":{},"appRules":[{}],"browserRules":[]}"#))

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
            let json = "{\"schemaVersion\":1,\"preferences\":{},\"appRules\":[],\"browserRules\":[\(record)]}"
            XCTAssertThrowsError(try decode(json), record)
        }
    }

    func testDuplicateBrowserMatchesAreRejectedAfterNormalization() {
        XCTAssertThrowsError(try decode(#"{"schemaVersion":1,"preferences":{},"appRules":[],"browserRules":[{"typeValue":1,"value":"Example.com"},{"typeValue":1,"value":" example.com. "}]}"#))
    }

    private func decode(_ json: String) throws -> SettingsBackup {
        try SettingsBackup.decode(from: Data(json.utf8))
    }

    private struct LegacyDateEnvelope: Decodable {
        let schemaVersion: Int
        let appRules: [LegacyRuleDate]
        let browserRules: [LegacyRuleDate]
    }

    private struct LegacyRuleDate: Decodable {
        let createdAt: Date?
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

    private static let legacyBackup = #"""
    {
      "schemaVersion": 1,
      "preferences": {
        "isEnhancedModeEnabled": true,
        "isEnableURLSwitchForSafari": true,
        "isRestorePreviouslyUsedInputSource": true,
        "systemWideDefaultKeyboardId": "com.apple.keylayout.ABC",
        "browserAddressDefaultKeyboardId": "com.apple.keylayout.US",
        "isCJKVFixEnabled": {"retired": true},
        "cJKVFixStrategy": ["unsupported-retired-strategy"],
        "indicatorInfo": "unsupported-retired-enum",
        "indicatorPosition": {"malformed": true},
        "isEnableAlwaysOnIndicator": true,
        "shortcutTriggerMode": ["malformed"],
        "isFunctionKeysEnabled": true,
        "isShowIconInMenuBar": false
      },
      "appRules": [{
        "bundleId": "com.example.Editor",
        "bundleName": "Editor",
        "createdAt": "2026-10-20T12:00:00Z",
        "url": "file:///Applications/Editor.app",
        "inputSourceId": "com.apple.keylayout.ABC",
        "keyboardRestoreStrategy": "RestorePreviouslyUsedOne",
        "hideIndicator": {"invalid": true},
        "forceEnglishPunctuation": true,
        "functionKeyModeRaw": ["malformed"]
      }],
      "browserRules": [{
        "createdAt": "2026-10-20T12:00:00Z",
        "disabled": false,
        "typeValue": 0,
        "value": "example.com",
        "sample": "https://example.com/page",
        "inputSourceId": "com.apple.keylayout.US",
        "keyboardRestoreStrategyRaw": "UseDefaultKeyboardInstead",
        "hideIndicator": "invalid"
      }],
      "keyboardConfigs": "malformed",
      "hotKeyGroups": {"malformed": true},
      "keyboardShortcuts": ["malformed"]
    }
    """#
}
