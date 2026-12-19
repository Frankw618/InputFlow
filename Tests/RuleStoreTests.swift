import AppKit
import Combine
import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class RuleStoreTests: XCTestCase {
    func testApplicationPickerResolvesBothPinyinSpellingsWithoutRewritingRawIDs() throws {
        let context = try makeContext()
        let id = "com.apple.inputmethod.SCIM.ITABC"
        let pair = "\(id)::\(id)"
        let full = PickerItem(id: pair, title: "Pinyin", toolTip: pair)
        let first = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
        let second = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
        func selection(_ a: String?, _ b: String?) -> PickerItem {
            first.inputSourceId = a
            second.inputSourceId = b
            return ApplicationDetail.keyboardSelection(for: [first, second], available: [.empty, full]) { raw in
                guard let raw, InputSource.resolvedSourceIndex(raw, in: [(id, id)]) != nil else { return nil }
                return pair
            }
        }
        XCTAssertEqual(selection(id, pair), full)
        XCTAssertEqual(first.inputSourceId, id)
        XCTAssertEqual(second.inputSourceId, pair)
        XCTAssertEqual(selection(nil, ""), .empty)
        XCTAssertEqual(selection(id, ""), .mixed)
        XCTAssertEqual(selection("missing-1", "missing-2"), .mixed)
        XCTAssertEqual(selection("missing-1", "missing-1").id, "missing-1")
    }

    func testTemporaryLookupTimeoutRechecksPageWithoutASecondNotification() async throws {
        let context = try makeContext()
        let page = try XCTUnwrap(URL(string: "https://fixture.example.org/"))
        let rule = makeRule(in: context, type: .domain, value: "fixture.example.org")
        rule.inputSourceId = "Pinyin"
        try context.save()
        let cache = BrowserRuleLookupCache(context: context)
        let owner = NSRunningApplication.current
        let events = PassthroughSubject<NSRunningApplication.WatchAXOutput, Never>()
        let done = expectation(description: "lookup recovers under the history barrier")
        var lookups = 0
        var checks = 0
        let reader = BrowserObservation(read: { _ in .init(url: page, addressBar: false) }, schedule: { _, work in
            checks += 1
            return AXObservationRetry.scheduleOnMain(after: 0, action: work)
        })
        let token = reader.pages(
            for: .init(pid: owner.processIdentifier, browser: .Safari), events: events.eraseToAnyPublisher(),
            retaining: owner, eligible: { true }, verifyOwner: { .allowed }, hasAddressDefault: { true },
            lookup: { url in
                XCTAssertTrue(reader.isReading)
                lookups += 1
                var time: TimeInterval = 0
                return cache.lookup(matching: url, now: {
                    defer { if lookups == 1 { time += 0.06 } }
                    return time
                })
            }
        ).sink { app in
            XCTAssertFalse(app.isUnresolvedWebsite)
            XCTAssertEqual(app.getBrowserInfo()?.rule?.inputSourceId, "Pinyin")
            done.fulfill()
        }
        defer { token.cancel() }
        events.send((owner, nil, true))
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(checks, 1)
        XCTAssertEqual(lookups, 2)
        XCTAssertFalse(reader.isReading)
    }

    func testMenuSamplesKeepOnlyOriginAndHandleInternalPages() throws {
        for (raw, expected) in [
            ("https://john:password@example.com:8443/a?token=secret#fragment", "https://example.com:8443"),
            ("chrome://settings/?q=private", "chrome://settings"),
            ("https://[::1]:9000/path", "https://[::1]:9000"),
            ("chrome://history/?q=search", "chrome://history")
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(BrowserRuleSample.origin(of: url), expected)
            XCTAssertEqual(BrowserRuleSample.testURL(expected)?.host, url.host)
        }
        XCTAssertEqual(BrowserRuleSample.testURL("example.com:8080/page")?.port, 8080)
        XCTAssertNil(BrowserRuleSample.testURL(""))
        for internalPage in ["about:blank", "view-source:https://example.com"] {
            XCTAssertEqual(BrowserRuleSample.testURL(internalPage)?.absoluteString, internalPage)
        }
    }

    func testMenuCreationRemovesSensitiveDataWithoutOverwritingEditorSample() throws {
        let context = try makeContext()
        let raw = try XCTUnwrap(URL(string: "https://u:p@example.com:8443/private?q=test#fragment"))
        try RuleStore.performChanges(in: context) {
            try RuleStore.updateBrowserInputSource("EN", for: raw, in: context)
        }
        let rule = try XCTUnwrap(context.fetch(BrowserRule.fetchRequest()).first)
        XCTAssertEqual(rule.sample, "https://example.com:8443")
        XCTAssertEqual(rule.value, "example.com")
        try RuleStore.performChanges(in: context) { rule.sample = "personal test sample" }
        try RuleStore.performChanges(in: context) {
            try RuleStore.updateBrowserInputSource("ZH", for: raw, in: context)
        }
        XCTAssertEqual(rule.sample, "personal test sample")
        XCTAssertEqual(rule.inputSourceId, "ZH")
    }

    func testNoOpWritesDoNotCreateANewRuleRevision() throws {
        let context = try makeContext()
        var rule: BrowserRule!
        XCTAssertTrue(try RuleStore.performChanges(in: context) {
            rule = self.makeRule(in: context, type: .domain, value: "example.com")
            rule.inputSourceId = "original"
        })
        XCTAssertFalse(try RuleStore.performChanges(in: context) {})
        XCTAssertFalse(try RuleStore.performChanges(in: context) { rule.inputSourceId = "original" })
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(try RuleStore.performChanges(in: context) { rule.inputSourceId = "changed" })
        XCTAssertEqual(rule.inputSourceId, "changed")
        XCTAssertTrue(try RuleStore.performChanges(in: context) { context.delete(rule) })
        XCTAssertFalse(context.hasChanges)
    }

    func testCommittedLookupCacheReusesSnapshotAndRejectsUnsavedChanges() throws {
        let context = try makeContext()
        let rule = makeRule(in: context, type: .domainSuffix, value: "example.com")
        try context.save()
        context.processPendingChanges()
        let cache = BrowserRuleLookupCache(context: context)
        let url = URL(string: "https://example.com/")!
        XCTAssertTrue(cache.lookup(matching: url).rule === rule)
        XCTAssertTrue(cache.lookup(matching: URL(string: "https://mail.example.com/")!).rule === rule)
        XCTAssertEqual(cache.snapshotBuildCount, 1)

        rule.value = "unsaved.example"
        XCTAssertFalse(cache.lookup(matching: url).isComplete)
        context.rollback()
        context.processPendingChanges()
        XCTAssertTrue(cache.lookup(matching: url).rule === rule)
        XCTAssertEqual(cache.snapshotBuildCount, 2)

        try RuleStore.performChanges(in: context) { rule.value = "saved.example" }
        context.processPendingChanges()
        XCTAssertNil(cache.lookup(matching: url).rule)
        XCTAssertTrue(cache.lookup(matching: URL(string: "https://saved.example/")!).rule === rule)
        XCTAssertEqual(cache.snapshotBuildCount, 3)
    }

    func testLookupCacheDoesNotReturnOldEntitiesAcrossReplacementAndReset() throws {
        let context = try makeContext()
        let oldRule = makeRule(in: context, type: .domain, value: "old.example")
        try context.save()
        let oldID = oldRule.objectID
        let cache = BrowserRuleLookupCache(context: context)
        XCTAssertEqual(cache.lookup(matching: URL(string: "https://old.example/")!).rule?.objectID, oldID)

        let source = try makeContext()
        let replacement = makeRule(in: source, type: .domain, value: "new.example")
        let backup = SettingsBackup(app: .current, preferences: SettingsBackupPreferences(), appRules: [],
                                    browserRules: [SettingsBackupBrowserRule(replacement)])
        try PreparedSettingsImport(backup, over: .init()).replaceRules(in: context)
        context.reset()
        XCTAssertNil(oldRule.managedObjectContext)
        XCTAssertNil(cache.lookup(matching: URL(string: "https://old.example/")!).rule)
        let current = try XCTUnwrap(cache.lookup(matching: URL(string: "https://new.example/")!).rule)
        XCTAssertNotEqual(current.objectID, oldID)
        XCTAssertTrue(current.managedObjectContext === context)
    }

    func testLookupCachePreservesPriorityAndIncompleteRegexResult() throws {
        let context = try makeContext()
        let first = makeRule(in: context, type: .urlRegex, value: String(repeating: "a", count: 16_385))
        first.createdAt = Date(timeIntervalSince1970: 1)
        let later = makeRule(in: context, type: .domain, value: "example.com")
        later.createdAt = Date(timeIntervalSince1970: 2)
        try context.save()
        let cache = BrowserRuleLookupCache(context: context)
        let url = URL(string: "https://example.com/")!
        XCTAssertFalse(cache.lookup(matching: url).isComplete)
        try RuleStore.performChanges(in: context) { first.value = String(repeating: " ", count: 16_385) }
        XCTAssertFalse(cache.lookup(matching: url).isComplete)
        try RuleStore.performChanges(in: context) { first.disabled = true }
        XCTAssertTrue(cache.lookup(matching: url).rule === later)
        try RuleStore.performChanges(in: context) {
            first.type = .domainSuffix
            first.value = "example.com"
            first.disabled = false
        }
        XCTAssertTrue(cache.lookup(matching: url).rule === first)
        var clockReads = 0
        XCTAssertFalse(cache.lookup(matching: url, now: {
            // The existing common deadline still gates even a prepared match.
            clockReads += 1
            return clockReads == 1 ? 0 : 0.06
        }).isComplete)
    }

    func testMenuSelectionSharesLookupAndRebindsAfterCommittedReplacement() throws {
        let context = try makeContext()
        let original = makeRule(in: context, type: .domain, value: "example.com")
        original.inputSourceId = "before"
        try context.save()
        var currentRule: BrowserRule? = original
        var lookupCount = 0
        let changes = PassthroughSubject<Void, Never>()
        let selection = RuleMenuSelection(
            changes: changes.eraseToAnyPublisher(), inputSourceKeyPath: \BrowserRule.inputSourceId,
            lookup: { lookupCount += 1; return currentRule }, resolveSourceID: { $0 }
        )
        var received = [String?](repeating: nil, count: 7)
        let tokens = (0..<7).map { index in
            selection.$selectedInputSourceID.sink { received[index] = $0 }
        }
        defer { tokens.forEach { $0.cancel() } }
        XCTAssertEqual(lookupCount, 1)
        XCTAssertEqual(received.compactMap { $0 }, Array(repeating: "before", count: 7))

        original.inputSourceId = "unsaved"
        XCTAssertEqual(lookupCount, 1)
        XCTAssertEqual(selection.selectedInputSourceID, "unsaved")
        context.rollback()
        XCTAssertEqual(selection.selectedInputSourceID, "before")

        try RuleStore.performChanges(in: context) {
            context.delete(original)
            let replacement = self.makeRule(in: context, type: .domain, value: "example.com")
            replacement.inputSourceId = "after"
            currentRule = replacement
        }
        changes.send(())
        XCTAssertEqual(lookupCount, 2)
        XCTAssertEqual(received.compactMap { $0 }, Array(repeating: "after", count: 7))
        currentRule = nil
        changes.send(())
        XCTAssertEqual(lookupCount, 3)
        XCTAssertTrue(received.allSatisfy { $0 == nil })
    }

    func testMenuCreatesCanonicalIPv6RuleAndReusesEquivalentSpelling() throws {
        let context = try makeContext()
        let url = URL(string: "http://[::1]:8080/")!
        try RuleStore.performChanges(in: context) {
            try RuleStore.updateBrowserInputSource("first", for: url, in: context)
        }
        let rule = try XCTUnwrap(context.fetch(BrowserRule.fetchRequest()).first)
        XCTAssertEqual(rule.value, "::1")
        XCTAssertThrowsError(try RuleStore.validateUniqueBrowserRule(
            type: .domain, value: "[0:0:0:0:0:0:0:1]", in: context
        ))
        try RuleStore.performChanges(in: context) {
            try RuleStore.updateBrowserInputSource("second", for: URL(string: "http://[0:0:0:0:0:0:0:1]/")!, in: context)
        }
        XCTAssertEqual(try context.count(for: BrowserRule.fetchRequest()), 1)
        XCTAssertEqual(rule.inputSourceId, "second")
    }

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
            app: .current, preferences: SettingsBackupPreferences(), appRules: [],
            browserRules: [SettingsBackupBrowserRule(newRule)]
        )
        try PreparedSettingsImport(backup, over: .init()).replaceRules(in: context)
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
            XCTAssertTrue(BrowserRule.validate(type: rule.type, url: URL(string: "https://other.example.com/page")!,
                                                   value: rule.value ?? ""))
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
        guard case .resourceLimit = result else { return XCTFail("Expected an unresolved higher-priority rule") }
        XCTAssertFalse(result.canRetry)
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
