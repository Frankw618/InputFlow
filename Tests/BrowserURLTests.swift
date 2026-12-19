import XCTest
@testable import Input_Source_Pro

@MainActor
final class BrowserURLTests: XCTestCase {
    func testBrowserReadFailureDoesNotBecomeNewTab() {
        for browser in Browser.allCases {
            var reads = 0
            let result = PreferencesVM.browserURL(
                for: browser.rawValue, isAccessibilityEnabled: true, isEnabled: { _ in true },
                readURL: { _ in reads += 1; return nil }
            )

            XCTAssertNil(result, browser.rawValue)
            XCTAssertEqual(reads, 1, browser.rawValue)
        }
    }

    func testExplicitSafariNewTabRemainsRecognized() {
        let result = PreferencesVM.browserURL(
            for: Browser.Safari.rawValue, isAccessibilityEnabled: true, isEnabled: { _ in true },
            readURL: { _ in Browser.normalizedTabURL(URL(string: "favorites://")!) }
        )

        XCTAssertEqual(result, .newtab)
    }

    func testUnavailablePermissionDisabledBrowserAndUnknownAppDoNotReadURL() {
        var reads = 0
        for (bundleID, permitted, enabled) in [
            (Browser.Safari.rawValue, false, true),
            (Browser.Safari.rawValue, true, false),
            ("com.example.editor", true, true)
        ] {
            let result = PreferencesVM.browserURL(
                for: bundleID, isAccessibilityEnabled: permitted, isEnabled: { _ in enabled },
                readURL: { _ in reads += 1; return URL(string: "https://example.com/") }
            )
            XCTAssertNil(result)
        }

        XCTAssertEqual(reads, 0)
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

    func testInternalNewTabPagesStillNormalize() {
        for string in ["favorites://", "edge://newtab/", "chrome://newtab/",
                       "chrome://new-tab-page/?source=button", "chrome://vivaldi-webui/", "about:newtab"] {
            XCTAssertEqual(Browser.normalizedTabURL(URL(string: string)!), .newtab, string)
        }
    }
}
