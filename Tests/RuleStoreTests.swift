import AppKit
import Combine
import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class RuleStoreTests: XCTestCase {
    func testBrowserSelectionClearsAfterCommittedImportNotification() throws {
        let context = try makeContext()
        let oldRule = makeRule(in: context, type: .domain, value: "old.example")
        try context.save()
        var selection: Set<BrowserRule> = [oldRule]
        let notifier = RuntimeRuleChangeNotifier()
        let token = notifier.changes.sink {
            selection = BrowserRulesSettingsView.selectionAfterCommittedChanges(selection, in: context)
        }
        defer { token.cancel() }

        let sourceContext = try makeContext()
        let newRule = makeRule(in: sourceContext, type: .domain, value: "new.example")
        let backup = SettingsBackup(
            app: .unknown, preferences: SettingsBackupPreferences(), appRules: [],
            browserRules: [SettingsBackupBrowserRule(newRule)]
        )
        try backup.replaceRules(in: context)
        XCTAssertFalse(context.hasChanges)
        // PreferencesVM.importSettingsBackup sends this only after replacement
        // commits; the selection must not retain the detached old rule then.
        notifier.notify()

        XCTAssertTrue(selection.isEmpty)
        XCTAssertEqual(try context.fetch(BrowserRule.fetchRequest()).map(\.value), ["new.example"])
    }

    func testBrowserSelectionSurvivesRollbackButDropsCommittedDeletion() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domain, value: "example.com")
        try context.save()
        var selection: Set<BrowserRule> = [rule]
        let notifier = RuntimeRuleChangeNotifier()
        let contextToken = NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: context
        ).sink { _ in
            selection = BrowserRulesSettingsView.selectionAfterCommittedChanges(selection, in: context)
        }
        let ruleToken = notifier.changes.sink {
            selection = BrowserRulesSettingsView.selectionAfterCommittedChanges(selection, in: context)
        }
        defer { contextToken.cancel(); ruleToken.cancel() }

        context.delete(rule)
        context.processPendingChanges()
        XCTAssertTrue(context.hasChanges)
        XCTAssertEqual(selection, [rule])
        context.rollback()
        context.processPendingChanges()
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(selection, [rule])

        try RuleStore.performChanges(in: context) { context.delete(rule) }
        notifier.notify()
        XCTAssertTrue(selection.isEmpty)
    }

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

    func testUnicodeAndPunycodeCannotCreateDuplicateDomainRules() throws {
        let context = try makeContext()
        _ = makeRule(in: context, type: .domain, value: "例子.测试")
        try context.save()
        XCTAssertThrowsError(try RuleStore.validateUniqueBrowserRule(
            type: .domain, value: "xn--fsqu00a.xn--0zwm56d", in: context
        ))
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

    func testRuleScanStopsAtItsSharedBudget() throws {
        let context = try makeContext()
        let first = makeRule(in: context, type: .domain, value: "other.example")
        let later = makeRule(in: context, type: .domain, value: "example.com")
        var clockReads = 0
        let result = BrowserRule.lookup(
            matching: URL(string: "https://example.com")!, inPriorityOrder: [first, later],
            now: {
                clockReads += 1
                return clockReads < 3 ? 0 : 0.06
            }
        )
        XCTAssertFalse(result.isComplete)
        XCTAssertNil(result.rule)
        guard case .timedOut = result else { return XCTFail("Expected a timeout, not a completed no-match lookup") }
        XCTAssertEqual(clockReads, 3)
    }

    func testTimedOutHigherPriorityRegexDoesNotApplyALowerPriorityRule() throws {
        let context = try makeContext()
        let slow = makeRule(in: context, type: .urlRegex, value: #"^https://example[.]com/(?:(a+)+b|a+!)$"#)
        let later = makeRule(in: context, type: .domain, value: "example.com")
        let url = URL(string: "https://example.com/" + String(repeating: "a", count: 18) + "!")!
        var clockReads = 0
        let result = BrowserRule.lookup(matching: url, inPriorityOrder: [slow, later], now: {
            clockReads += 1
            // Expire the individual 25 ms budget while the group's 50 ms
            // budget still permits another rule, which must not be evaluated.
            return clockReads < 7 ? 0 : 0.03
        })
        XCTAssertFalse(result.isComplete)
        XCTAssertNil(result.rule)
        guard case .timedOut = result else { return XCTFail("Expected a timeout, not a lower-priority match") }
        XCTAssertGreaterThanOrEqual(clockReads, 7)
    }

    func testCompletedLookupDistinguishesMatchedRuleFromNoMatch() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domain, value: "example.com")
        let matched = BrowserRule.lookup(matching: URL(string: "https://example.com")!, inPriorityOrder: [rule])
        XCTAssertTrue(matched.isComplete)
        XCTAssertTrue(matched.rule === rule)

        let unmatched = BrowserRule.lookup(matching: URL(string: "https://other.example")!, inPriorityOrder: [rule])
        XCTAssertTrue(unmatched.isComplete)
        XCTAssertNil(unmatched.rule)
        guard case .noMatch = unmatched else { return XCTFail("Expected a completed no-match lookup") }
    }

    func testOversizedLegacyRegexDoesNotFallThroughToALowerPriorityRule() throws {
        let context = try makeContext()
        let oversized = makeRule(in: context, type: .urlRegex, value: String(repeating: "a", count: 16_385))
        let lower = makeRule(in: context, type: .domain, value: "example.com")
        let result = BrowserRule.lookup(matching: URL(string: "https://example.com")!,
                                        inPriorityOrder: [oversized, lower])
        XCTAssertFalse(result.isComplete)
        XCTAssertNil(result.rule)
        guard case .unavailable = result else { return XCTFail("Expected an unresolved higher-priority rule") }
    }

    func testMenuTimeoutNeitherUpdatesALowerRuleNorInsertsANewRule() throws {
        for includesLowerRule in [false, true] {
            let context = try makeContext()
            let slow = makeRule(in: context, type: .urlRegex, value: #"^https://example[.]com/(?:(a+)+b|a+!)$"#)
            slow.createdAt = Date(timeIntervalSince1970: 1)
            slow.inputSourceId = "original-high-priority"
            if includesLowerRule {
                let lower = makeRule(in: context, type: .domain, value: "example.com")
                lower.createdAt = Date(timeIntervalSince1970: 2)
                lower.inputSourceId = "original-lower-priority"
            }
            try context.save()
            let original = try context.fetch(BrowserRule.fetchRequest()).map { ($0.objectID, $0.inputSourceId) }
            let url = URL(string: "https://example.com/" + String(repeating: "a", count: 18) + "!")!
            var clockReads = 0
            XCTAssertThrowsError(try RuleStore.performChanges(in: context) {
                try RuleStore.updateBrowserInputSource("must-not-be-saved", for: url, in: context, now: {
                    clockReads += 1
                    return clockReads < 7 ? 0 : 0.03
                })
            }) { error in
                guard let error = error as? RuleValidationError, case .browserRuleMatchingTimedOut = error else {
                    return XCTFail("Expected the explicit matching-timeout error")
                }
            }

            XCTAssertFalse(context.hasChanges)
            XCTAssertEqual(try context.count(for: BrowserRule.fetchRequest()), original.count)
            for (id, sourceID) in original {
                XCTAssertEqual((try context.existingObject(with: id) as? BrowserRule)?.inputSourceId, sourceID)
            }
        }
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

    func testDefaultPickerKeepsMissingSelectionAndUsesRestoredSourceWithoutDuplicates() {
        let english = PickerItem(id: "english", title: "English", toolTip: nil)
        let missingID = "missing-ime::mode"
        let unavailable = PickerItem.includingInputSourceSelection(missingID, in: [.empty, english])
        XCTAssertEqual(unavailable.map(\.id), ["", "english", missingID])
        XCTAssertEqual(unavailable.last?.toolTip, missingID)

        let restored = PickerItem(id: missingID, title: "Restored Input Method", toolTip: missingID)
        XCTAssertEqual(PickerItem.includingInputSourceSelection(missingID, in: [.empty, english, restored]),
                       [.empty, english, restored])
        XCTAssertEqual(PickerItem.includingInputSourceSelection("", in: [.empty, english]), [.empty, english])
    }

    func testNativePickerDeliversDisplayedValueAndRejectsDisabledOrMissingSelection() {
        let english = PickerItem(id: "english", title: "English", toolTip: nil)
        var received: [PickerItem] = []
        let picker = PopUpButtonPicker(
            items: [PickerItem.mixed, english],
            isItemEnabled: { $0.id != PickerItem.mixed.id },
            isItemSelected: { $0 == english },
            getTitle: { $0.title }, getToolTip: { $0.toolTip },
            onSelect: { received.append($0) }
        )
        let coordinator = picker.makeCoordinator()
        let control = NSPopUpButton()
        control.addItems(withTitles: ["Mixed", "English"])
        control.selectItem(at: 1)
        coordinator.selectItem(control)
        XCTAssertEqual(received, [english])

        control.selectItem(at: 0)
        coordinator.selectItem(control)
        control.removeAllItems()
        coordinator.selectItem(control)
        XCTAssertEqual(received, [english])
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
