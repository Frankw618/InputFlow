import XCTest
@testable import Input_Source_Pro

final class BrowserURLTests: XCTestCase {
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
