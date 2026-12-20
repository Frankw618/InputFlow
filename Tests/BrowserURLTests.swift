import XCTest
@testable import Input_Source_Pro

@MainActor
final class BrowserURLTests: XCTestCase {
    func testBrowserReadFailureDoesNotBecomeNewTab() {
        let result = BrowserObservation.Snapshot.capture(addressBar: { false }, page: { nil })
        XCTAssertNil(result.url)
        XCTAssertTrue(result.needsPage)
    }

    func testPermissionAndIndividualBrowserSettingsControlObservation() throws {
        let name = "InputFlow.BrowserURLTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var prefs = Preferences(defaults: defaults)
        for browser in Browser.allCases {
            XCTAssertNil(PreferencesVM.observedBrowser(for: browser.rawValue, trusted: true, preferences: prefs))
            prefs[browser] = true
            XCTAssertNil(PreferencesVM.observedBrowser(for: browser.rawValue, trusted: false, preferences: prefs))
            XCTAssertEqual(PreferencesVM.observedBrowser(for: browser.rawValue, trusted: true, preferences: prefs), browser)
        }
        for id in [nil, "com.example.browser", "com.google.Chrome.other", "com.apple.Safari.other"] {
            XCTAssertNil(PreferencesVM.observedBrowser(for: id, trusted: true, preferences: prefs))
        }
    }

    func testChromeUsesTheWindowDocumentEvenWhenOmniboxSuggestionsArePresent() throws {
        let website = "https://example.com:8443/path?q=one%20two#editor"
        let selected = try XCTUnwrap(Browser.documentURL(website).map(Browser.normalizedTabURL))
        XCTAssertEqual(selected.absoluteString, website)
        XCTAssertTrue(BrowserRule.validate(type: .urlRegex, url: selected, value: #"\?q=one%20two#editor$"#))
        XCTAssertEqual(Browser.documentURL("chrome://settings/search").map(Browser.normalizedTabURL)?.host, "settings")
        XCTAssertEqual(Browser.documentURL("chrome://newtab/").map(Browser.normalizedTabURL), .newtab)
        for invalid in [nil, "", "relative", "not a URL", "chrome-extension://other/overlay"] {
            XCTAssertNil(Browser.documentURL(invalid).map(Browser.normalizedTabURL))
        }
    }

    func testFragmentsAndQueriesReachRegexMatchingUnchanged() {
        let url = URL(string: "https://example.com/?mode=edit#/zh")!
        let runtimeURL = Browser.normalizedTabURL(url)
        XCTAssertEqual(runtimeURL, url)
        XCTAssertTrue(BrowserRule.validate(type: .urlRegex, url: runtimeURL, value: #"/#/zh$|#/zh$"#))
        XCTAssertEqual(BrowserRule.validate(type: .urlRegex, url: runtimeURL, value: "#/zh$"),
                       BrowserRule.validate(type: .urlRegex, url: url, value: "#/zh$"))
    }

    func testMentioningInternalURLDoesNotTurnWebpageIntoNewTab() {
        let url = URL(string: "https://example.com/help?next=chrome://newtab/#section")!
        XCTAssertEqual(Browser.normalizedTabURL(url), url)
    }

    func testInternalPageIdentityStaysStableForURLRegexRules() {
        XCTAssertTrue(BrowserRule.validate(type: .urlRegex, url: .newtab, value: "^isp://newtab$"))
        XCTAssertFalse(BrowserRule.validate(type: .urlRegex, url: .newtab, value: "^inputflow:"))
    }

    func testInternalNewTabPagesStillNormalize() {
        for string in ["favorites://", "chrome://newtab/", "chrome://new-tab-page/?source=button"] {
            XCTAssertEqual(Browser.normalizedTabURL(URL(string: string)!), .newtab, string)
        }
    }
}
