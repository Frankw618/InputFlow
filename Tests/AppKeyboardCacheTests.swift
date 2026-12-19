import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class AppKeyboardCacheTests: XCTestCase {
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
            XCTAssertEqual(cache.sourceID(for: "browser_rule"), "ZH")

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
            XCTAssertEqual(cache.sourceID(for: key), "ZH")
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
            XCTAssertEqual(cache.sourceID(for: key), "ZH")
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

    func testDisablingThenReenablingRestoreDoesNotResurrectAppHistoryAfterPruningBudgetExpires() {
        let cache = AppKeyboardCache()
        cache.save(key: "ordinary", context: .init(bundleID: "ordinary", websiteURL: nil), inputSourceID: "ZH")
        cache.save(key: "app-override", context: .init(bundleID: "app-override", websiteURL: nil), inputSourceID: "JA")
        cache.save(key: "browser_override", context: .init(bundleID: "browser", websiteURL: URL(string: "https://override.example")), inputSourceID: "FR")
        let policies = CurrentValueSubject<Bool, Never>(true)
        var invalidations = 0
        let token = InputSourceCoordinator.restorePolicyChanges(policies.eraseToAnyPublisher())
            .sink { restore in
                invalidations += 1
                var clockReads = 0
                cache.prune(
                    // Expire before the first budgeted lookup, independent of
                    // dictionary order. App policy cleanup must already be done.
                    now: {
                        clockReads += 1
                        return clockReads == 1 ? 0 : 0.06
                    },
                    keepingApplications: { key, _ in
                        PreferencesVM.shouldRestoreKeyboard(
                            global: restore, appRestores: key == "app-override", appUsesDefault: false,
                            websiteStrategy: nil
                        )
                    },
                    keepingWebsites: { _, _ in
                        return PreferencesVM.shouldRestoreKeyboard(
                            global: restore, appRestores: false, appUsesDefault: false,
                            websiteStrategy: .RestorePreviouslyUsedOne
                        )
                    }
                )
            }
        defer { token.cancel() }

        policies.send(false)
        XCTAssertNil(cache.sourceID(for: "ordinary"))
        policies.send(true)

        XCTAssertEqual(invalidations, 2)
        XCTAssertNil(cache.sourceID(for: "ordinary"))
        XCTAssertEqual(cache.sourceID(for: "app-override"), "JA")
        XCTAssertEqual(cache.sourceID(for: "browser_override"), "FR")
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
        for site in ["one", "two", "three"] { XCTAssertEqual(cache.sourceID(for: site), "ZH") }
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

    func testEverySupportedBrowserHasAnAddressBarDetectorIncludingThorium() {
        XCTAssertEqual(Set(Browser.allCases.map(\.rawValue)), Set(BrowserThatCanWatchBrowserAddressFocus.allBundleIdentifiers))
        XCTAssertEqual(BrowserThatCanWatchBrowserAddressFocus.createBy(bundleIdentifier: Browser.Thorium.rawValue)?.browser,
                       .Thorium)
    }
}
