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
        preferences[.safari] = true
        let original = ApplicationVM.SwitchingPreferences(preferences)
        preferences[.chrome] = true
        let chrome = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertFalse(chrome.affectsFocus(comparedWith: original, browser: .safari, addressBar: true))
        XCTAssertFalse(chrome.affectsFocus(comparedWith: original, browser: nil, addressBar: false))
        XCTAssertTrue(chrome.affectsFocus(comparedWith: original, browser: .chrome, addressBar: false))
        preferences.browserAddressDefaultKeyboardId = "Pinyin"
        let address = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertFalse(address.affectsFocus(comparedWith: chrome, browser: .safari, addressBar: false))
        XCTAssertTrue(address.affectsFocus(comparedWith: chrome, browser: .safari, addressBar: true))
        preferences.systemWideDefaultKeyboardId = "US"
        let global = ApplicationVM.SwitchingPreferences(preferences)
        XCTAssertTrue(global.affectsFocus(comparedWith: address, browser: nil, addressBar: false))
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

    func testRuleLookupInvalidationPrecedesPublication() {
        let notifier = RuntimeRuleChangeNotifier()
        var events: [String] = []
        let token = notifier.changes.sink { events.append("published") }
        defer { token.cancel() }
        notifier.notify(beforePublishing: { events.append("invalidated") })
        XCTAssertEqual(events, ["invalidated", "published"])
    }
}
