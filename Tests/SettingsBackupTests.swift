import CoreData
import XCTest
@testable import Input_Source_Pro

final class SettingsBackupTests: XCTestCase {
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

        try decode(Self.legacyBackup).replaceRules(in: context)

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
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(SettingsBackup.self, from: Data(json.utf8))
        try backup.validate()
        return backup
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
