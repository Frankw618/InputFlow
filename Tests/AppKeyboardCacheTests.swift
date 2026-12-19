import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class AppKeyboardCacheTests: XCTestCase {
    func testOversizedHistoryPayloadDoesNotEvictOrdinaryHistory() {
        let cache = AppKeyboardCache(capacity: 2)
        save("A", in: cache)
        save("B", in: cache)
        let longURL = URL(string: "https://example.com/?q=" + String(repeating: "x", count: 16_384))!
        cache.save(key: "large", context: .init(bundleID: "browser", websiteURL: longURL), inputSourceID: "EN")
        XCTAssertNil(cache.sourceID(for: "large"))
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        XCTAssertEqual(cache.sourceID(for: "B"), "EN")
    }

    func testOversizedReplacementRemovesOldHistoryAndCountsUTF8Bytes() {
        let cache = AppKeyboardCache()
        save("A", in: cache)
        cache.save(key: "A", context: .init(bundleID: "A", websiteURL: nil),
                   inputSourceID: String(repeating: "中", count: 6_000))
        XCTAssertNil(cache.sourceID(for: "A"))
        save("A", source: "ZH", in: cache)
        XCTAssertEqual(cache.sourceID(for: "A"), "ZH")
    }

    func testCapacityEvictsOnlyTheLeastRecentlyUsedEntry() {
        let cache = AppKeyboardCache(capacity: 2)
        save("A", in: cache)
        save("B", in: cache)
        save("C", in: cache)

        XCTAssertNil(cache.sourceID(for: "A"))
        XCTAssertEqual(cache.sourceID(for: "B"), "EN")
        XCTAssertEqual(cache.sourceID(for: "C"), "EN")
    }

    func testReadingEntryRefreshesItsRecency() {
        let cache = AppKeyboardCache(capacity: 2)
        save("A", in: cache)
        save("B", in: cache)
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        save("C", in: cache)

        XCTAssertNil(cache.sourceID(for: "B"))
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        XCTAssertEqual(cache.sourceID(for: "C"), "EN")
    }

    func testUpdatingEntryRefreshesItsRecency() {
        let cache = AppKeyboardCache(capacity: 2)
        save("A", in: cache)
        save("B", in: cache)
        save("A", source: "ZH", in: cache)
        save("C", in: cache)

        XCTAssertNil(cache.sourceID(for: "B"))
        XCTAssertEqual(cache.sourceID(for: "A"), "ZH")
        XCTAssertEqual(cache.sourceID(for: "C"), "EN")
    }

    func testOverwritingSameKeyDoesNotConsumeAdditionalCapacity() {
        let cache = AppKeyboardCache(capacity: 2)
        save("A", in: cache)
        save("B", in: cache)
        for index in 0..<20 { save("A", source: "source-\(index)", in: cache) }

        XCTAssertEqual(cache.sourceID(for: "A"), "source-19")
        XCTAssertEqual(cache.sourceID(for: "B"), "EN")
    }

    func testDefaultCapacityIsHardLimitedTo512Entries() {
        for requestedCapacity in [512, 1_024] {
            let cache = requestedCapacity == 512 ? AppKeyboardCache() : AppKeyboardCache(capacity: requestedCapacity)
            for index in 0..<600 { save("site-\(index)", in: cache) }

            let retained = (0..<600).filter { cache.sourceID(for: "site-\($0)") != nil }
            XCTAssertEqual(retained, Array(88..<600))
            XCTAssertEqual(retained.count, 512)
        }
    }

    func testPruningAndOwnerRemovalPreserveRecencyOfSurvivors() {
        let cache = AppKeyboardCache(capacity: 3)
        save("A", in: cache)
        cache.save(key: "B", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        save("C", in: cache)
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        cache.prune(keepingApplications: { _, _ in true }, keepingWebsites: { _, _ in false })
        save("D", in: cache)
        cache.remove(byBundleId: "A")
        save("E", in: cache)
        save("F", in: cache)

        for removed in ["A", "B", "C"] { XCTAssertNil(cache.sourceID(for: removed)) }
        for retained in ["D", "E", "F"] { XCTAssertEqual(cache.sourceID(for: retained), "EN") }

        cache.clear()
        for key in ["G", "H", "I", "J"] { save(key, in: cache) }
        for removed in ["D", "E", "F", "G"] { XCTAssertNil(cache.sourceID(for: removed)) }
        for retained in ["H", "I", "J"] { XCTAssertEqual(cache.sourceID(for: retained), "EN") }
    }

    func testAccessSequenceRolloverPreservesEvictionOrder() {
        let cache = AppKeyboardCache(capacity: 2, initialAccessSequence: .max - 2)
        save("A", in: cache)
        save("B", in: cache)
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        save("C", in: cache)

        XCTAssertNil(cache.sourceID(for: "B"))
        XCTAssertEqual(cache.sourceID(for: "A"), "EN")
        XCTAssertEqual(cache.sourceID(for: "C"), "EN")
    }

    func testNonPositiveCapacityDoesNotRetainHistory() {
        for capacity in [0, -1] {
            let cache = AppKeyboardCache(capacity: capacity)
            save("A", in: cache)
            XCTAssertNil(cache.sourceID(for: "A"))
        }
    }

    func testApplicationExitRemovesBareIDAndWebsiteKeysOnlyForThatApplication() {
        let cache = AppKeyboardCache()
        cache.save(key: "app", context: .init(bundleID: "app", websiteURL: nil), inputSourceID: "EN")
        cache.save(key: "app_example.com", context: .init(bundleID: "app", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        cache.save(key: "app2", context: .init(bundleID: "app2", websiteURL: nil), inputSourceID: "FR")
        cache.remove(byBundleId: "app")
        XCTAssertNil(cache.sourceID(for: "app"))
        XCTAssertNil(cache.sourceID(for: "app_example.com"))
        XCTAssertEqual(cache.sourceID(for: "app2"), "FR")
    }

    func testApplicationExitUsesStoredOwnerInsteadOfCacheKeyPrefix() {
        let cache = AppKeyboardCache()
        cache.save(key: "app_example.com", context: .init(bundleID: "app", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        cache.save(key: "app_variant", context: .init(bundleID: "app_variant", websiteURL: nil), inputSourceID: "EN")
        cache.remove(byBundleId: "app")
        XCTAssertNil(cache.sourceID(for: "app_example.com"))
        XCTAssertEqual(cache.sourceID(for: "app_variant"), "EN")
    }

    func testIncompleteWebsiteLookupsDeferCachePruning() {
        for lookup in [BrowserRule.LookupResult.timedOut, .unavailable] {
            let cache = AppKeyboardCache()
            cache.save(key: "browser_rule", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
            cache.prune { _, _ in
                guard lookup.isComplete else { return nil }
                return false
            }
            XCTAssertNil(cache.sourceID(for: "browser_rule"))
            // A newly resolved context in this same policy revision can safely
            // recover the retained value; unknown state alone cannot use it.
            XCTAssertEqual(cache.sourceID(for: "browser_rule", validatedForCurrentPolicy: true), "ZH")

            // A later conclusive invalidation still removes the entry.
            cache.prune { _, _ in false }
            XCTAssertNil(cache.sourceID(for: "browser_rule"))
        }
    }

    func testPruningStopsAfterTheFirstIncompleteLookup() {
        let cache = AppKeyboardCache()
        for key in ["first", "second", "third"] {
            cache.save(key: key, context: .init(bundleID: key, websiteURL: nil), inputSourceID: "ZH")
        }
        var checked: [String] = []
        cache.prune { key, _ in
            checked.append(key)
            return checked.count == 1 ? false : nil
        }
        XCTAssertEqual(checked.count, 2)
        guard let removed = checked.first else { return XCTFail("Expected one conclusive invalidation") }
        XCTAssertNil(cache.sourceID(for: removed))
        for key in ["first", "second", "third"] where key != removed {
            XCTAssertNil(cache.sourceID(for: key))
            XCTAssertEqual(cache.sourceID(for: key, validatedForCurrentPolicy: true), "ZH")
        }
    }

    func testPruningBudgetPreservesEntriesThatHaveNotBeenChecked() {
        let cache = AppKeyboardCache()
        for key in ["first", "second", "third"] {
            cache.save(key: key, context: .init(bundleID: key, websiteURL: nil), inputSourceID: "ZH")
        }
        var clockReads = 0
        var checked: [String] = []
        cache.prune(now: {
            clockReads += 1
            return clockReads < 3 ? 0 : 0.06
        }) { key, _ in
            checked.append(key)
            return false
        }
        XCTAssertEqual(checked.count, 1)
        guard let removed = checked.first else { return XCTFail("Expected one conclusive invalidation") }
        XCTAssertNil(cache.sourceID(for: removed))
        for key in ["first", "second", "third"] where key != removed {
            XCTAssertNil(cache.sourceID(for: key))
            XCTAssertEqual(cache.sourceID(for: key, validatedForCurrentPolicy: true), "ZH")
        }
    }

    func testUnchangedGlobalPolicyDoesNotInvalidateHistory() {
        let values = CurrentValueSubject<Bool, Never>(false)
        let cache = AppKeyboardCache()
        cache.save(key: "app", context: .init(bundleID: "app", websiteURL: nil), inputSourceID: "ZH")
        var invalidations = 0
        let token = InputSourceCoordinator.restorePolicyChanges(values.eraseToAnyPublisher())
            .sink { _ in invalidations += 1 }
        defer { token.cancel() }
        values.send(false)
        values.send(false)
        XCTAssertEqual(invalidations, 0)
        XCTAssertEqual(cache.sourceID(for: "app"), "ZH")
        values.send(true)
        values.send(true)
        values.send(false)
        XCTAssertEqual(invalidations, 2)
    }

    func testGlobalPolicyChangePreservesExplicitAppAndWebsiteOverrides() {
        let cache = AppKeyboardCache()
        for key in ["ordinary", "app-override", "browser_example.com"] {
            cache.save(key: key, context: .init(bundleID: key, websiteURL: nil), inputSourceID: "ZH")
        }
        cache.prune { key, _ in
            PreferencesVM.shouldRestoreKeyboard(
                global: false, appRestores: key == "app-override", appUsesDefault: false,
                websiteStrategy: key == "browser_example.com" ? .RestorePreviouslyUsedOne : nil
            )
        }
        XCTAssertNil(cache.sourceID(for: "ordinary"))
        XCTAssertEqual(cache.sourceID(for: "app-override"), "ZH")
        XCTAssertEqual(cache.sourceID(for: "browser_example.com"), "ZH")
    }

    func testGlobalToggleClearsOrdinaryHistoryAndPreservesExplicitOverridesWithoutURLMatching() {
        let cache = AppKeyboardCache()
        save("ordinary", source: "ZH", in: cache)
        save("app-override", source: "JA", in: cache)
        cache.save(key: "browser_normal", context: .init(bundleID: "browser", websiteURL: URL(string: "https://normal.example")), inputSourceID: "ZH")
        cache.save(key: "browser_override", context: .init(bundleID: "browser", websiteURL: URL(string: "https://override.example"),
                                                         websiteRestoreStrategy: .RestorePreviouslyUsedOne), inputSourceID: "FR")
        for restore in [false, true] {
            cache.pruneGlobalPolicy { _, context in
                PreferencesVM.shouldRestoreKeyboard(
                    global: restore, appRestores: context.bundleID == "app-override", appUsesDefault: false,
                    websiteStrategy: context.websiteRestoreStrategy
                )
            }
        }
        XCTAssertNil(cache.sourceID(for: "ordinary"))
        XCTAssertNil(cache.sourceID(for: "browser_normal"))
        XCTAssertEqual(cache.sourceID(for: "app-override"), "JA")
        XCTAssertEqual(cache.sourceID(for: "browser_override"), "FR")
    }

    func testUnvalidatedWebsiteCannotResurrectUnderANewerPolicy() {
        for incomplete in [false, true] {
            let cache = AppKeyboardCache()
            cache.save(key: "browser_site", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
            // Either an exhausted pass budget or an inconclusive lookup leaves
            // the prior value retained but ineligible during this revision.
            cache.prune(maximumDuration: incomplete ? 0.05 : 0, keeping: { _, _ in nil })
            XCTAssertNil(cache.sourceID(for: "browser_site"))
            cache.prune { _, _ in true }
            XCTAssertNil(cache.sourceID(for: "browser_site", validatedForCurrentPolicy: true))
        }
    }

    func testGlobalToggleDoesNotReapproveAnEarlierUnresolvedRuleRevision() {
        let cache = AppKeyboardCache()
        cache.save(key: "site", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com"),
                                              websiteRestoreStrategy: .RestorePreviouslyUsedOne), inputSourceID: "ZH")
        cache.prune { _, _ in nil }
        cache.pruneGlobalPolicy { _, _ in true }
        XCTAssertNil(cache.sourceID(for: "site", validatedForCurrentPolicy: true))
    }

    func testFreshManualChoiceReplacesAnUnvalidatedHistoricalEntry() {
        let cache = AppKeyboardCache()
        let context = AppKeyboardCache.Context(bundleID: "browser", websiteURL: URL(string: "https://example.com"))
        cache.save(key: "site", context: context, inputSourceID: "ZH")
        cache.prune { _, _ in nil }
        cache.save(key: "site", context: context, inputSourceID: "JA")
        XCTAssertEqual(cache.sourceID(for: "site"), "JA")
        cache.pruneGlobalPolicy { _, _ in true }
        XCTAssertEqual(cache.sourceID(for: "site"), "JA")
    }

    func testUpdatedWebsiteOverrideIsUsedByLaterGlobalToggle() {
        let cache = AppKeyboardCache()
        cache.save(key: "site", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        cache.prune { _, _ in true }
        cache.refreshWebsitePolicy(for: "site", strategy: .RestorePreviouslyUsedOne)
        cache.pruneGlobalPolicy { _, context in
            PreferencesVM.shouldRestoreKeyboard(global: false, appRestores: false, appUsesDefault: false,
                                                websiteStrategy: context.websiteRestoreStrategy)
        }
        XCTAssertEqual(cache.sourceID(for: "site"), "ZH")
    }

    func testApplicationPruningCompletesBeforeBoundedWebsiteWork() {
        let cache = AppKeyboardCache()
        for app in ["ordinary", "app-override"] {
            cache.save(key: app, context: .init(bundleID: app, websiteURL: nil), inputSourceID: "ZH")
        }
        for site in ["one", "two", "three"] {
            cache.save(key: site, context: .init(bundleID: "browser", websiteURL: URL(string: "https://\(site).example")), inputSourceID: "ZH")
        }
        var time: TimeInterval = 0
        var checkedApplications = Set<String>()
        var websiteChecks = 0
        cache.prune(
            now: { time },
            keepingApplications: { key, _ in
                checkedApplications.insert(key)
                return key == "app-override"
            },
            keepingWebsites: { _, _ in
                websiteChecks += 1
                time += 0.06
                return true
            }
        )

        XCTAssertEqual(checkedApplications, ["ordinary", "app-override"])
        XCTAssertEqual(websiteChecks, 1)
        XCTAssertNil(cache.sourceID(for: "ordinary"))
        XCTAssertEqual(cache.sourceID(for: "app-override"), "ZH")
        XCTAssertEqual(["one", "two", "three"].filter { cache.sourceID(for: $0) != nil }.count, 1)
        for site in ["one", "two", "three"] {
            XCTAssertEqual(cache.sourceID(for: site, validatedForCurrentPolicy: true), "ZH")
        }
    }

    func testWebsiteAndApplicationOverridesTakePrecedenceOverGlobalPolicy() {
        XCTAssertFalse(PreferencesVM.shouldRestoreKeyboard(global: true, appRestores: true,
                                                          appUsesDefault: false, websiteStrategy: .UseDefaultKeyboardInstead))
        XCTAssertTrue(PreferencesVM.shouldRestoreKeyboard(global: false, appRestores: false,
                                                         appUsesDefault: true, websiteStrategy: .RestorePreviouslyUsedOne))
        XCTAssertFalse(PreferencesVM.shouldRestoreKeyboard(global: true, appRestores: false,
                                                          appUsesDefault: true, websiteStrategy: nil))
        XCTAssertTrue(PreferencesVM.shouldRestoreKeyboard(global: false, appRestores: true,
                                                         appUsesDefault: false, websiteStrategy: nil))
    }

    func testOnlyStableSafariAndChromeHaveIndependentWebsitePreferences() throws {
        XCTAssertEqual(Browser.allCases.map(\.rawValue), ["com.apple.Safari", "com.google.Chrome"])
        let name = "InputFlow.BrowserTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "isEnableURLSwitchForSafari")
        var preferences = Preferences(defaults: defaults)
        XCTAssertTrue(preferences[.Safari])
        XCTAssertFalse(preferences[.Chrome])
        preferences[.Chrome] = true
        XCTAssertTrue(defaults.bool(forKey: "isEnableURLSwitchForChrome"))
        XCTAssertTrue(preferences[.Safari])
        preferences[.Safari] = false
        XCTAssertTrue(preferences[.Chrome])
        XCTAssertNil(Browser(rawValue: "com.example.browser"))
        for browser in Browser.allCases {
            XCTAssertFalse(browser.displayName.isEmpty)
            var backup = SettingsBackupPreferences()
            backup.enabledBrowsers = [browser]
            let record = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: [String]]
            XCTAssertEqual(record, ["enabledBrowsers": [browser.rawValue]])
        }
    }

    private func save(_ key: String, source: String = "EN", in cache: AppKeyboardCache) {
        cache.save(key: key, context: .init(bundleID: key, websiteURL: nil), inputSourceID: source)
    }
}
