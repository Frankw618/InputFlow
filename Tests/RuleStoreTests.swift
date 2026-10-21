import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class RuleStoreTests: XCTestCase {
    func testMenuChangePreservesSuffixAndRegexScope() throws {
        for (type, value) in [(BrowserRuleType.domainSuffix, "example.com"), (.urlRegex, #"^https://.*\.example\.com/"#)] {
            let context = try makeContext()
            let rule = makeRule(in: context, type: type, value: value)
            rule.inputSourceId = "before"
            rule.sample = "original sample"
            rule.keyboardRestoreStrategyRaw = KeyboardRestoreStrategy.RestorePreviouslyUsedOne.rawValue
            try context.save()
            let identifier = rule.objectID

            try RuleStore.performChanges(in: context) {
                try RuleStore.updateBrowserInputSource("after", for: URL(string: "https://mail.example.com/inbox")!, in: context)
            }

            let records = try context.fetch(BrowserRule.fetchRequest())
            XCTAssertEqual(records.map(\.objectID), [identifier])
            XCTAssertEqual(rule.type, type)
            XCTAssertEqual(rule.value, value)
            XCTAssertEqual(rule.inputSourceId, "after")
            XCTAssertEqual(rule.sample, "original sample")
            XCTAssertEqual(rule.keyboardRestoreStrategy, .RestorePreviouslyUsedOne)
            XCTAssertTrue(rule.validate(url: URL(string: "https://other.example.com/page")!))
        }
    }

    func testMenuReenablesExistingDisabledExactRuleWithoutDuplicatingIt() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domain, value: "example.com")
        rule.disabled = true
        try context.save()
        try RuleStore.performChanges(in: context) {
            try RuleStore.updateBrowserInputSource("new-source", for: URL(string: "https://example.com")!, in: context)
        }
        XCTAssertEqual(try context.count(for: BrowserRule.fetchRequest()), 1)
        XCTAssertFalse(rule.disabled)
        XCTAssertEqual(rule.inputSourceId, "new-source")
    }

    func testSaveFailureRollsBackEditsAndInsertsBeforeNextOperation() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domain, value: "example.com")
        rule.inputSourceId = "original"
        try context.save()

        XCTAssertThrowsError(try RuleStore.performChanges(in: context) {
            rule.inputSourceId = "must-not-survive"
            _ = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context)
        })

        XCTAssertEqual(rule.inputSourceId, "original")
        XCTAssertEqual(try context.count(for: AppRule.fetchRequest()), 0)
        XCTAssertFalse(context.hasChanges)
        try RuleStore.performChanges(in: context) { rule.disabled = true }
        XCTAssertEqual(rule.inputSourceId, "original")
        XCTAssertTrue(rule.disabled)
    }

    func testTransactionDoesNotCommitOrDiscardUnrelatedPendingChanges() throws {
        let context = try makeContext()
        _ = makeRule(in: context, type: .domain, value: "pending.example")
        var operationRan = false
        XCTAssertThrowsError(try RuleStore.performChanges(in: context) { operationRan = true })
        XCTAssertFalse(operationRan)
        XCTAssertTrue(context.hasChanges)
    }

    func testDuplicateMatcherValidationUsesNormalizedDomain() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domain, value: "Example.com")
        try context.save()
        XCTAssertThrowsError(try RuleStore.validateUniqueBrowserRule(type: .domain, value: " example.com. ", in: context))
        XCTAssertEqual(try RuleStore.validateUniqueBrowserRule(type: .domain, value: " example.com. ", excluding: rule, in: context), "example.com")
        XCTAssertEqual(try context.count(for: BrowserRule.fetchRequest()), 1)
    }

    func testFirstMatchUsesTheSameOrderAsPersistentFetch() throws {
        let context = try makeContext()
        let newer = makeRule(in: context, type: .domain, value: "app.example.com")
        newer.createdAt = Date(timeIntervalSince1970: 20)
        let older = makeRule(in: context, type: .domainSuffix, value: "example.com")
        older.createdAt = Date(timeIntervalSince1970: 10)
        try context.save()
        let request = BrowserRule.fetchRequest()
        request.sortDescriptors = BrowserRule.sortDescriptors
        let ordered = try context.fetch(request)
        XCTAssertEqual(ordered.map(\.objectID), [older.objectID, newer.objectID])
        XCTAssertTrue(BrowserRule.firstEnabledRule(matching: URL(string: "https://app.example.com")!, in: [newer, older]) === older)

        newer.createdAt = older.createdAt
        try context.save()
        XCTAssertEqual(BrowserRule.ordered([newer, older]).map(\.objectID), try context.fetch(request).map(\.objectID))
        older.disabled = true
        XCTAssertTrue(BrowserRule.firstEnabledRule(matching: URL(string: "https://app.example.com")!, in: [older, newer]) === newer)
    }

    func testUnavailableInputSourceKeepsRawIdentifierUntilChanged() {
        let english = PickerItem(id: "english", title: "English", toolTip: nil)
        let unavailable = PickerItem.inputSourceSelection(rawID: "missing-ime::mode", available: [english])
        XCTAssertEqual(unavailable.id, "missing-ime::mode")
        XCTAssertEqual(unavailable.toolTip, "missing-ime::mode")
        XCTAssertNotEqual(unavailable, .empty)
        XCTAssertEqual(PickerItem.inputSourceSelection(rawID: "english", available: [english]), english)
        XCTAssertEqual(PickerItem.inputSourceSelection(rawID: "", available: [english]), .empty)
    }

    func testMalformedDomainsAndRegexCannotMatchOrBeSaved() {
        for domain in ["", " ", "https://example.com", "example.com/path", "host:443", "a..example", "-bad.example"] {
            XCTAssertThrowsError(try BrowserRule.validatedValue(type: .domain, value: domain), domain)
        }
        for pattern in ["", " ", "["] {
            XCTAssertThrowsError(try BrowserRule.validatedValue(type: .urlRegex, value: pattern), pattern)
            XCTAssertFalse(BrowserRule.validate(type: .urlRegex, url: URL(string: "https://example.com")!, value: pattern))
        }
        XCTAssertEqual(try? BrowserRule.validatedValue(type: .domainSuffix, value: " .EXAMPLE.com. "), "example.com")
    }

    private func makeRule(in context: NSManagedObjectContext, type: BrowserRuleType, value: String) -> BrowserRule {
        let rule = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
        rule.createdAt = Date()
        rule.type = type
        rule.value = value
        return rule
    }

    private func makeContext() throws -> NSManagedObjectContext {
        let modelURL = try XCTUnwrap([Bundle.main, Bundle(for: AppRule.self)].lazy.compactMap {
            $0.url(forResource: "Main", withExtension: "momd")
        }.first)
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }
}
