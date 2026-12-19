import AppKit
import XCTest
@testable import Input_Source_Pro

@MainActor
final class AppKindComparisonTests: XCTestCase {
    private let app = NSRunningApplication.current

    func testFocusedAddressBarCreatesBrowserInfoWithoutURL() {
        let browserInfo = AppKind.makeBrowserInfo(
            focusedElement: nil,
            isFocusOnInputContainer: true,
            url: nil,
            rule: nil,
            isFocusedOnAddressBar: true
        )

        XCTAssertNil(browserInfo.url)
        XCTAssertTrue(browserInfo.isFocusedOnAddressBar)
    }

    func testMissingURLOutsideAddressBarPreservesBrowserContext() {
        let browserInfo = AppKind.makeBrowserInfo(
            focusedElement: nil,
            isFocusOnInputContainer: true,
            url: nil,
            rule: nil,
            isFocusedOnAddressBar: false
        )

        let kind = AppKind.browser(app: app, info: browserInfo)
        XCTAssertNotNil(kind.getBrowserInfo())
        XCTAssertTrue(kind.isUnresolvedWebsite)
        XCTAssertNil(kind.getId(), "Unknown websites must not use the app-wide restore cache")
    }

    func testFocusedAddressBarPreservesObservedPageURL() {
        let url = URL(string: "https://example.com/page")!
        let browserInfo = AppKind.makeBrowserInfo(
            focusedElement: nil,
            isFocusOnInputContainer: true,
            url: url,
            rule: nil,
            isFocusedOnAddressBar: true
        )

        XCTAssertEqual(browserInfo.url, url)
    }

    func testAddressBarTextMutationDoesNotChangeContext() {
        let previous = browser(url: URL(string: "https://example.com")!, addressBarFocused: true)
        let current = browser(url: URL(string: "https://search.invalid/n")!, addressBarFocused: true)

        XCTAssertTrue(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testEnteringAddressBarChangesContextWhenDetectionIsEnabled() {
        let url = URL(string: "https://example.com")!
        let previous = browser(url: url, addressBarFocused: false)
        let current = browser(url: url, addressBarFocused: true)

        XCTAssertFalse(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testLeavingAddressBarChangesContextWhenDetectionIsEnabled() {
        let url = URL(string: "https://example.com")!
        let previous = browser(url: url, addressBarFocused: true)
        let current = browser(url: url, addressBarFocused: false)

        XCTAssertFalse(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testNavigationChangesContextOutsideAddressBar() {
        let previous = browser(url: URL(string: "https://example.com")!, addressBarFocused: false)
        let current = browser(url: URL(string: "https://example.com/next")!, addressBarFocused: false)

        XCTAssertFalse(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testFragmentNavigationChangesContextOutsideAddressBar() {
        let previous = browser(url: URL(string: "https://example.com/#/en"), addressBarFocused: false)
        let current = browser(url: URL(string: "https://example.com/#/zh"), addressBarFocused: false)
        XCTAssertFalse(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testFragmentEditsDoNotSwitchWhileAddressBarRemainsFocused() {
        let previous = browser(url: URL(string: "https://example.com/#/en"), addressBarFocused: true)
        let current = browser(url: URL(string: "https://example.com/#/zh"), addressBarFocused: true)
        XCTAssertTrue(current.isSameAppOrWebsite(with: previous, detectAddressBar: true))
    }

    func testNormalAndBrowserWithUnknownURLAreDifferentContexts() {
        let normal = AppKind.normal(
            app: app,
            info: (focusedElement: nil, isFocusOnInputContainer: true)
        )
        let unknownBrowser = browser(url: nil, addressBarFocused: true)

        XCTAssertFalse(unknownBrowser.isSameAppOrWebsite(with: normal, detectAddressBar: true))
        XCTAssertFalse(normal.isSameAppOrWebsite(with: unknownBrowser, detectAddressBar: true))
    }

    func testNewTabURLDoesNotCreateWebsiteId() {
        let newTab = browser(url: .newtab, addressBarFocused: false)

        XCTAssertNil(newTab.getId())
        XCTAssertFalse(newTab.isUnresolvedWebsite, "Confirmed new tabs can use the configured default")
    }

    func testAddressBarWithoutURLStillAllowsAddressBarKeyboardRule() {
        let addressBar = browser(url: nil, addressBarFocused: true)
        XCTAssertFalse(addressBar.isUnresolvedWebsite)
        XCTAssertNil(addressBar.getId())
    }

    func testUnfinishedRuleLookupDoesNotUseWebsiteOrApplicationCache() {
        let kind = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
            focusedElement: nil, isFocusOnInputContainer: true,
            url: URL(string: "https://example.com"), rule: nil,
            isFocusedOnAddressBar: false, isRuleLookupComplete: false
        ))
        XCTAssertTrue(kind.isUnresolvedWebsite)
        XCTAssertNil(kind.getId())
        let resolved = browser(url: URL(string: "https://example.com"), addressBarFocused: false)
        XCTAssertFalse(resolved.isSameAppOrWebsite(with: kind, detectAddressBar: true),
                       "A recovered lookup must reapply the website rule even when its URL is unchanged")
    }

    private func browser(url: URL?, addressBarFocused: Bool) -> AppKind {
        return .browser(
            app: app,
            info: (
                focusedElement: nil,
                isFocusOnInputContainer: true,
                url: url,
                rule: nil,
                isFocusedOnAddressBar: addressBarFocused,
                isRuleLookupComplete: true
            )
        )
    }
}
