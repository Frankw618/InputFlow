import AppKit
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class AppKindComparisonTests: XCTestCase {
    private let app = NSRunningApplication.current

    func testDeferredWebsiteSelectionCannotEscapeToAnotherAddressBarTab() {
        let first = browser(url: URL(string: "https://first.example/"), addressBarFocused: true)
        XCTAssertTrue(first.authorizesSelection(in: first, hasAddressDefault: false))
        for next in [URL.newtab, nil, URL(string: "https://other.example/")] {
            let address = browser(url: next, addressBarFocused: true)
            XCTAssertTrue(first.isSameAppOrWebsite(with: address, detectAddressBar: true))
            XCTAssertFalse(first.authorizesSelection(in: address, hasAddressDefault: false))
            XCTAssertTrue(first.authorizesSelection(in: address, hasAddressDefault: true))
            XCTAssertFalse(first.authorizesSelection(in: browser(url: next, addressBarFocused: false),
                                                     hasAddressDefault: true))
        }
        XCTAssertFalse(first.authorizesSelection(in: nil, hasAddressDefault: true))
    }

    func testAddressBarMenuFollowsLatestTabWithoutReapplyingSelection() {
        let events = PassthroughSubject<AppKind?, Never>()
        let forced = PassthroughSubject<AppKind?, Never>()
        var latest: AppKind?
        var selectionCount = 0
        let token = ApplicationObservation.contexts(
            observations: events.eraseToAnyPublisher(), forcedRefreshes: forced.eraseToAnyPublisher(),
            recordLatest: { latest = $0 },
            sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
        ).sink { context in
            selectionCount += 1
            XCTAssertEqual(latest?.getBrowserInfo()?.url, context?.getBrowserInfo()?.url,
                           "Selection authorization must see the incoming page, including the first event")
        }
        defer { token.cancel() }
        for url: URL? in [URL(string: "https://first.example"), .newtab, nil, URL(string: "https://other.example")] {
            events.send(browser(url: url, addressBarFocused: true))
            XCTAssertEqual(latest?.ruleMenuURL(reading: false), url)
            XCTAssertNil(latest?.ruleMenuURL(reading: true))
            XCTAssertEqual(selectionCount, 1)
        }
        forced.send(browser(url: .newtab, addressBarFocused: true))
        XCTAssertEqual(selectionCount, 2)
        XCTAssertEqual(latest?.ruleMenuURL(reading: false), .newtab)
        events.send(nil)
        XCTAssertNil(latest)
        XCTAssertEqual(selectionCount, 3)
    }

    func testChoiceMadeWhileLoadingSurvivesRecoveryButDoesNotLeakIntoNavigation() {
        let first = browser(url: URL(string: "https://example.com/1"), addressBarFocused: false)
        let unknown = browser(url: nil, addressBarFocused: false)
        let next = browser(url: URL(string: "https://example.com/2"), addressBarFocused: false)
        var choice = BrowserChoice<String>()
        XCTAssertFalse(choice.shouldApply(unknown, after: nil, focusRevision: 1))
        choice.externalChange("Pinyin", in: unknown, reading: true, focusRevision: 1)
        XCTAssertNil(choice.verified(unknown))
        XCTAssertFalse(choice.shouldApply(first, after: unknown, focusRevision: 1))
        XCTAssertNil(choice.verified(first), "An unknown origin is never a website history choice")
        XCTAssertNil(choice.verified(first))
        XCTAssertTrue(choice.shouldApply(next, after: first, focusRevision: 1))
        choice.externalChange("Pinyin", in: next, reading: true, focusRevision: 1)
        XCTAssertEqual(choice.verified(next), "Pinyin", "A deduplicated result still finishes the manual choice")
        XCTAssertTrue(choice.shouldApply(first, after: next, focusRevision: 1))
    }

    func testShortBrowserGapDoesNotCreateAnExtraVisitOrLoseABrowserChange() {
        let page = browser(url: URL(string: "https://example.com/1"), addressBarFocused: false)
        let unknown = browser(url: nil, addressBarFocused: false)
        let address = browser(url: nil, addressBarFocused: true)
        var choice = BrowserChoice<String>()
        XCTAssertFalse(choice.shouldApply(unknown, after: page, focusRevision: 1))
        XCTAssertFalse(choice.shouldApply(page, after: unknown, focusRevision: 1))
        XCTAssertNil(choice.verified(page))
        XCTAssertFalse(choice.shouldApply(unknown, after: page, focusRevision: 1))
        XCTAssertTrue(choice.shouldApply(address, after: unknown, focusRevision: 1))
        XCTAssertNil(choice.verified(address))
        choice.externalChange("Pinyin", in: address, reading: true, focusRevision: 1)
        let ordinary = AppKind.normal(app: app)
        XCTAssertTrue(choice.shouldApply(ordinary, after: address, focusRevision: 1))
        XCTAssertFalse(choice.shouldApply(unknown, after: ordinary, focusRevision: 1))
        XCTAssertTrue(choice.shouldApply(page, after: unknown, focusRevision: 1))
    }

    func testAddressBarChoiceDoesNotSuppressOrPolluteTheNextFocusedWebsite() {
        let address = browser(url: nil, addressBarFocused: true)
        let page = browser(url: URL(string: "https://example.com/1"), addressBarFocused: false)
        let next = browser(url: URL(string: "https://other.example.com"), addressBarFocused: false)
        for first in [address, page] {
            var choice = BrowserChoice<String>()
            choice.externalChange("Pinyin", in: first, reading: true, focusRevision: 1)
            XCTAssertTrue(choice.shouldApply(next, after: first, focusRevision: 2))
            XCTAssertNil(choice.verified(next))
            choice.externalChange("Pinyin", in: first, reading: true, focusRevision: 2)
            XCTAssertFalse(choice.shouldApply(next, after: first, focusRevision: 2))
            XCTAssertNil(choice.verified(next), "Uncertain ownership never mutates other website history")
        }
    }

    func testKnownPageWithAnIncompleteMatchRespectsVerifiedAddressAndNavigationChanges() {
        let url = URL(string: "https://first.example/")
        let incomplete = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
            url: url, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false
        ))
        for next in [browser(url: url, addressBarFocused: true),
                     browser(url: URL(string: "https://second.example/"), addressBarFocused: false)] {
            var choice = BrowserChoice<String>()
            choice.externalChange("Pinyin", in: incomplete, reading: false, focusRevision: 1)
            XCTAssertTrue(choice.shouldApply(next, after: incomplete, focusRevision: 2))
            XCTAssertNil(choice.verified(next))
        }
        var choice = BrowserChoice<String>()
        choice.externalChange("Pinyin", in: incomplete, reading: false, focusRevision: 1)
        let samePage = browser(url: url, addressBarFocused: false)
        XCTAssertFalse(choice.shouldApply(samePage, after: incomplete, focusRevision: 2))
        XCTAssertEqual(choice.verified(samePage), "Pinyin", "An unchanged URL can use the confirmed Restore key")
        XCTAssertNil(choice.verified(samePage))
    }

    func testRuleRefreshSurvivesUnknownPageWithoutSuppressingTheNextMatch() {
        let page = browser(url: URL(string: "https://example.com"), addressBarFocused: false)
        let gap = browser(url: nil, addressBarFocused: false)
        var choice = BrowserChoice<String>()
        choice.invalidate()
        XCTAssertFalse(choice.shouldApply(gap, after: page, focusRevision: 1))
        XCTAssertNil(choice.verified(gap))
        XCTAssertTrue(choice.shouldApply(page, after: gap, focusRevision: 1))
        XCTAssertNil(choice.verified(page))
        XCTAssertFalse(choice.shouldApply(gap, after: page, focusRevision: 1))
        XCTAssertFalse(choice.shouldApply(page, after: gap, focusRevision: 1))
        XCTAssertNil(page.ruleMenuURL(reading: true))
        XCTAssertEqual(page.ruleMenuURL(reading: false), page.getBrowserInfo()?.url)
        XCTAssertNil(gap.ruleMenuURL(reading: false))
    }

    func testFocusedAddressBarCreatesBrowserInfoWithoutURL() {
        let browserInfo = AppKind.makeBrowserInfo(
            url: nil,
            rule: nil,
            isFocusedOnAddressBar: true
        )

        XCTAssertNil(browserInfo.url)
        XCTAssertTrue(browserInfo.isFocusedOnAddressBar)
    }

    func testMissingURLOutsideAddressBarPreservesBrowserContext() {
        let browserInfo = AppKind.makeBrowserInfo(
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
        let normal = AppKind.normal(app: app)
        let unknownBrowser = browser(url: nil, addressBarFocused: true)

        XCTAssertFalse(unknownBrowser.isSameAppOrWebsite(with: normal, detectAddressBar: true))
        XCTAssertFalse(normal.isSameAppOrWebsite(with: unknownBrowser, detectAddressBar: true))
    }

    func testNewTabURLDoesNotCreateWebsiteId() {
        let newTab = browser(url: .newtab, addressBarFocused: false)

        XCTAssertNil(newTab.getId())
        XCTAssertEqual(newTab.ruleMenuURL(reading: false), .newtab)
        XCTAssertFalse(newTab.isUnresolvedWebsite, "Confirmed new tabs can use the configured default")
    }

    func testAddressBarWithoutURLStillAllowsAddressBarKeyboardRule() {
        let addressBar = browser(url: nil, addressBarFocused: true)
        XCTAssertFalse(addressBar.isUnresolvedWebsite)
        XCTAssertNil(addressBar.getId())
    }

    func testUnfinishedRuleLookupDoesNotUseWebsiteOrApplicationCache() {
        let kind = AppKind.browser(app: app, info: AppKind.makeBrowserInfo(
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
                url: url,
                rule: nil,
                isFocusedOnAddressBar: addressBarFocused,
                isRuleLookupComplete: true
            )
        )
    }
}
