import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class RuntimeRuleChangeNotifierTests: XCTestCase {
    func testIndependentBrowserSwitchDoesNotReapplyTheOtherBrowsersRule() throws {
        let suite = "InputFlow.RevisionTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = Preferences(defaults: defaults)
        preferences[.Safari] = true
        let original = ApplicationVM.SwitchingPreferences(preferences)
        preferences[.Chrome] = true
        let chrome = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertFalse(chrome.affectsFocus(comparedWith: original, browser: .Safari, addressBar: true))
        XCTAssertFalse(chrome.affectsFocus(comparedWith: original, browser: nil, addressBar: false))
        XCTAssertTrue(chrome.affectsFocus(comparedWith: original, browser: .Chrome, addressBar: false))
        preferences.browserAddressDefaultKeyboardId = "Pinyin"
        let address = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertFalse(address.affectsFocus(comparedWith: chrome, browser: .Safari, addressBar: false))
        XCTAssertTrue(address.affectsFocus(comparedWith: chrome, browser: .Safari, addressBar: true))
        preferences.isRestorePreviouslyUsedInputSource = true
        let restore = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertTrue(restore.affectsFocus(comparedWith: address, browser: nil, addressBar: false))
    }

    func testChangesDoesNotEmitInitialVersion() {
        let notifier = RuntimeRuleChangeNotifier()
        var emissionCount = 0

        let token = notifier.changes.sink { emissionCount += 1 }
        defer { token.cancel() }

        XCTAssertEqual(emissionCount, 0)
    }

    func testNotifyIncrementsVersionAndEmitsChange() {
        let notifier = RuntimeRuleChangeNotifier()
        var emissionCount = 0

        let token = notifier.changes.sink { emissionCount += 1 }
        defer { token.cancel() }

        notifier.notify()
        notifier.notify()

        XCTAssertEqual(notifier.version, 2)
        XCTAssertEqual(emissionCount, 2)
    }

    func testRevisionCleanupFinishesBeforeObserversCanValidateHistory() {
        let cache = AppKeyboardCache()
        cache.save(key: "site", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        cache.prune { _, _ in nil }
        XCTAssertNil(cache.sourceID(for: "site"))

        let notifier = RuntimeRuleChangeNotifier()
        var observedSource: String?
        var receivedChange = false
        let token = notifier.changes.sink {
            receivedChange = true
            // A current context is allowed to revalidate same-revision data,
            // but never history unresolved by the preceding revision.
            observedSource = cache.sourceID(for: "site", validatedForCurrentPolicy: true)
        }
        defer { token.cancel() }
        notifier.notify(beforePublishing: {
            cache.prune { _, _ in true }
        })

        XCTAssertTrue(receivedChange)
        XCTAssertNil(observedSource)
        XCTAssertNil(cache.sourceID(for: "site", validatedForCurrentPolicy: true))
    }
}
