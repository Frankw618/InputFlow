import CoreData
import XCTest
@testable import Input_Source_Pro

final class LegacyRuleMigrationTests: XCTestCase {
    @MainActor
    func testCopiesOnlySupportedRuleFieldsAndLeavesLegacyStoreUnchanged() throws {
        let (source, destination) = try makeContexts()
        let app = makeAppRule(in: source, bundleID: "com.example.Editor")
        app.inputSourceId = "com.apple.keylayout.ABC"
        app.doRestoreKeyboard = true
        app.doNotRestoreKeyboard = false
        app.forceEnglishPunctuation = true
        app.functionKeyModeRaw = "functionKeys"
        app.hideIndicator = true
        let browser = NSEntityDescription.insertNewObject(
            forEntityName: "BrowserRule", into: source
        ) as! BrowserRule
        browser.createdAt = Date(timeIntervalSince1970: 100)
        browser.type = .urlRegex
        browser.value = "^https://example.com/"
        browser.sample = "https://example.com/page"
        browser.disabled = true
        browser.inputSourceId = "com.apple.keylayout.US"
        browser.keyboardRestoreStrategyRaw = KeyboardRestoreStrategy.UseDefaultKeyboardInstead.rawValue
        browser.hideIndicator = true
        let colors = NSEntityDescription.insertNewObject(
            forEntityName: "KeyboardConfig", into: source
        ) as! KeyboardConfig
        colors.id = "legacy-colors"
        let shortcuts = NSEntityDescription.insertNewObject(
            forEntityName: "HotKeyGroup", into: source
        ) as! HotKeyGroup
        shortcuts.id = "legacy-shortcuts"
        try source.save()
        var markedComplete = false

        let result = try LegacyRuleMigration.copyRules(
            from: source, into: destination, markCompleted: { markedComplete = true }
        )

        XCTAssertEqual(result, .migrated(appRules: 1, browserRules: 1))
        XCTAssertTrue(markedComplete)
        let copiedApp = try XCTUnwrap(destination.fetch(AppRule.fetchRequest()).first)
        XCTAssertEqual(copiedApp.bundleId, app.bundleId)
        XCTAssertEqual(copiedApp.bundleName, app.bundleName)
        XCTAssertEqual(copiedApp.createdAt, app.createdAt)
        XCTAssertEqual(copiedApp.url, app.url)
        XCTAssertEqual(copiedApp.inputSourceId, app.inputSourceId)
        XCTAssertTrue(copiedApp.doRestoreKeyboard)
        XCTAssertFalse(copiedApp.doNotRestoreKeyboard)
        XCTAssertFalse(copiedApp.forceEnglishPunctuation)
        XCTAssertNil(copiedApp.functionKeyModeRaw)
        XCTAssertFalse(copiedApp.hideIndicator)
        let copiedBrowser = try XCTUnwrap(destination.fetch(BrowserRule.fetchRequest()).first)
        XCTAssertEqual(copiedBrowser.type, .urlRegex)
        XCTAssertEqual(copiedBrowser.value, browser.value)
        XCTAssertEqual(copiedBrowser.sample, browser.sample)
        XCTAssertEqual(copiedBrowser.inputSourceId, browser.inputSourceId)
        XCTAssertEqual(copiedBrowser.keyboardRestoreStrategy, .UseDefaultKeyboardInstead)
        XCTAssertTrue(copiedBrowser.disabled)
        XCTAssertFalse(copiedBrowser.hideIndicator)
        XCTAssertEqual(try destination.count(for: KeyboardConfig.fetchRequest()), 0)
        XCTAssertEqual(try destination.count(for: HotKeyGroup.fetchRequest()), 0)
        XCTAssertFalse(source.hasChanges)
        XCTAssertTrue(app.forceEnglishPunctuation)
        XCTAssertTrue(browser.hideIndicator)
        XCTAssertEqual(try source.count(for: KeyboardConfig.fetchRequest()), 1)
        XCTAssertEqual(try source.count(for: HotKeyGroup.fetchRequest()), 1)
    }

    @MainActor
    func testExistingInputFlowRulesAreNotOverwrittenOrDuplicated() throws {
        let (source, destination) = try makeContexts()
        _ = makeAppRule(in: source, bundleID: "com.example.Legacy")
        try source.save()
        let existing = makeAppRule(in: destination, bundleID: "com.example.InputFlow")
        existing.inputSourceId = "current-choice"
        try destination.save()
        let existingID = existing.objectID
        var completedCount = 0

        let result = try LegacyRuleMigration.copyRules(
            from: source, into: destination, markCompleted: { completedCount += 1 }
        )

        XCTAssertEqual(result, .destinationHasRules)
        XCTAssertEqual(completedCount, 1)
        let rules = try destination.fetch(AppRule.fetchRequest())
        XCTAssertEqual(rules.map(\.objectID), [existingID])
        XCTAssertEqual(rules.first?.inputSourceId, "current-choice")
    }

    @MainActor
    func testBrowserOnlyDestinationAlsoPreventsMigration() throws {
        let (source, destination) = try makeContexts()
        _ = makeAppRule(in: source, bundleID: "com.example.Legacy")
        try source.save()
        let browser = NSEntityDescription.insertNewObject(
            forEntityName: "BrowserRule", into: destination
        ) as! BrowserRule
        browser.type = .domain
        browser.value = "current.example"
        try destination.save()
        var markedComplete = false

        let result = try LegacyRuleMigration.copyRules(
            from: source, into: destination, markCompleted: { markedComplete = true }
        )

        XCTAssertEqual(result, .destinationHasRules)
        XCTAssertTrue(markedComplete)
        XCTAssertEqual(try destination.count(for: AppRule.fetchRequest()), 0)
        XCTAssertEqual(try destination.fetch(BrowserRule.fetchRequest()).first?.value, "current.example")
    }

    @MainActor
    func testFailedSaveRollsBackAndDoesNotMarkMigrationComplete() throws {
        let (source, destination) = try makeContexts()
        // Missing required fields model a legacy record that cannot be saved in
        // the destination. Include another valid record to verify full rollback.
        _ = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: source)
        _ = makeAppRule(in: source, bundleID: "com.example.Valid")
        var markedComplete = false

        XCTAssertThrowsError(try LegacyRuleMigration.copyRules(
            from: source, into: destination, markCompleted: { markedComplete = true }
        ))

        XCTAssertFalse(markedComplete)
        XCTAssertFalse(destination.hasChanges)
        XCTAssertEqual(try destination.count(for: AppRule.fetchRequest()), 0)
        XCTAssertEqual(try destination.count(for: BrowserRule.fetchRequest()), 0)
        XCTAssertEqual(try source.count(for: AppRule.fetchRequest()), 2)
    }

    @MainActor
    func testRealSQLiteMigrationIsReadOnlyAndCompletionPreventsResurrection() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("inputflow-migration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("Main.sqlite")
        let suiteName = "InputFlow.LegacyRuleMigrationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var expectedDefaults: [String: Any] = [
            "unrelatedTestSentinel": "preserve-me",
            "systemWideDefaultKeyboardId": "fresh-default",
            "isRestorePreviouslyUsedInputSource": false,
        ]
        defaults.setPersistentDomain(expectedDefaults, forName: suiteName)

        let (_, destination) = try makeContexts()
        let model = try XCTUnwrap(destination.persistentStoreCoordinator?.managedObjectModel)
        let sourceCoordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let writableStore = try sourceCoordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: sourceURL, options: nil
        )
        let source = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        source.persistentStoreCoordinator = sourceCoordinator
        let app = makeAppRule(in: source, bundleID: "com.example.SQLiteLegacy")
        app.inputSourceId = "com.apple.keylayout.ABC"
        app.doRestoreKeyboard = true
        app.forceEnglishPunctuation = true
        app.hideIndicator = true
        app.functionKeyModeRaw = "functionKeys"
        let browser = NSEntityDescription.insertNewObject(
            forEntityName: "BrowserRule", into: source
        ) as! BrowserRule
        browser.type = .domainSuffix
        browser.value = "legacy.example"
        browser.sample = "https://legacy.example/page"
        browser.inputSourceId = "com.apple.keylayout.US"
        browser.keyboardRestoreStrategyRaw = KeyboardRestoreStrategy.UseDefaultKeyboardInstead.rawValue
        browser.hideIndicator = true
        let colors = NSEntityDescription.insertNewObject(
            forEntityName: "KeyboardConfig", into: source
        ) as! KeyboardConfig
        colors.id = "retired-color"
        let shortcuts = NSEntityDescription.insertNewObject(
            forEntityName: "HotKeyGroup", into: source
        ) as! HotKeyGroup
        shortcuts.id = "retired-shortcut"
        try source.save()
        source.reset()
        try sourceCoordinator.remove(writableStore)
        let sourceBytes = try Data(contentsOf: sourceURL)

        let result = try LegacyRuleMigration.migrateIfNeeded(
            into: destination, legacyStoreURL: sourceURL, defaults: defaults
        )

        XCTAssertEqual(result, .migrated(appRules: 1, browserRules: 1))
        let copiedApp = try XCTUnwrap(destination.fetch(AppRule.fetchRequest()).first)
        XCTAssertEqual(copiedApp.bundleId, "com.example.SQLiteLegacy")
        XCTAssertEqual(copiedApp.inputSourceId, "com.apple.keylayout.ABC")
        XCTAssertTrue(copiedApp.doRestoreKeyboard)
        XCTAssertFalse(copiedApp.forceEnglishPunctuation)
        XCTAssertFalse(copiedApp.hideIndicator)
        XCTAssertNil(copiedApp.functionKeyModeRaw)
        let copiedBrowser = try XCTUnwrap(destination.fetch(BrowserRule.fetchRequest()).first)
        XCTAssertEqual(copiedBrowser.type, .domainSuffix)
        XCTAssertEqual(copiedBrowser.value, "legacy.example")
        XCTAssertEqual(copiedBrowser.inputSourceId, "com.apple.keylayout.US")
        XCTAssertEqual(copiedBrowser.keyboardRestoreStrategy, .UseDefaultKeyboardInstead)
        XCTAssertFalse(copiedBrowser.hideIndicator)
        XCTAssertEqual(try destination.count(for: KeyboardConfig.fetchRequest()), 0)
        XCTAssertEqual(try destination.count(for: HotKeyGroup.fetchRequest()), 0)
        expectedDefaults[LegacyRuleMigration.completedKey] = true
        XCTAssertEqual(
            NSDictionary(dictionary: try XCTUnwrap(defaults.persistentDomain(forName: suiteName))),
            NSDictionary(dictionary: expectedDefaults)
        )
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)

        destination.delete(copiedApp)
        destination.delete(copiedBrowser)
        try destination.save()
        XCTAssertEqual(try LegacyRuleMigration.migrateIfNeeded(
            into: destination, legacyStoreURL: sourceURL, defaults: defaults
        ), .alreadyCompleted)
        XCTAssertEqual(try destination.count(for: AppRule.fetchRequest()), 0)
        XCTAssertEqual(try destination.count(for: BrowserRule.fetchRequest()), 0)

        let verificationStore = try sourceCoordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: sourceURL,
            options: [NSReadOnlyPersistentStoreOption: true]
        )
        defer { try? sourceCoordinator.remove(verificationStore) }
        let unchangedApp = try XCTUnwrap(source.fetch(AppRule.fetchRequest()).first)
        let unchangedBrowser = try XCTUnwrap(source.fetch(BrowserRule.fetchRequest()).first)
        XCTAssertEqual(unchangedApp.inputSourceId, "com.apple.keylayout.ABC")
        XCTAssertTrue(unchangedApp.doRestoreKeyboard)
        XCTAssertTrue(unchangedApp.forceEnglishPunctuation)
        XCTAssertEqual(unchangedApp.functionKeyModeRaw, "functionKeys")
        XCTAssertEqual(unchangedBrowser.value, "legacy.example")
        XCTAssertTrue(unchangedBrowser.hideIndicator)
        XCTAssertEqual(try source.count(for: KeyboardConfig.fetchRequest()), 1)
        XCTAssertEqual(try source.count(for: HotKeyGroup.fetchRequest()), 1)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
    }

    func testStoreLocationsAreExplicitAndSeparate() {
        XCTAssertEqual(InputFlowStorage.storeURL.lastPathComponent, "Main.sqlite")
        XCTAssertEqual(InputFlowStorage.storeURL.deletingLastPathComponent().lastPathComponent, "InputFlow")
        XCTAssertEqual(InputFlowStorage.legacyStoreURL.deletingLastPathComponent().lastPathComponent,
                       "Input Source Pro")
        XCTAssertNotEqual(InputFlowStorage.storeURL, InputFlowStorage.legacyStoreURL)
    }

    @MainActor
    private func makeAppRule(in context: NSManagedObjectContext, bundleID: String) -> AppRule {
        let rule = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
        rule.bundleId = bundleID
        rule.bundleName = bundleID
        rule.createdAt = Date(timeIntervalSince1970: 100)
        rule.url = URL(fileURLWithPath: "/Applications/Example.app")
        return rule
    }

    @MainActor
    private func makeContexts() throws -> (NSManagedObjectContext, NSManagedObjectContext) {
        let modelURL = try XCTUnwrap([Bundle.main, Bundle(for: AppRule.self)].lazy.compactMap {
            $0.url(forResource: "Main", withExtension: "momd")
        }.first)
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        func makeContext() throws -> NSManagedObjectContext {
            let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
            try coordinator.addPersistentStore(
                ofType: NSInMemoryStoreType, configurationName: nil, at: nil, options: nil
            )
            let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
            context.persistentStoreCoordinator = coordinator
            return context
        }
        return try (makeContext(), makeContext())
    }
}
