import AppKit
import AXSwift
import Foundation

@MainActor
enum AppKind {
    typealias BrowserInfo = (
        url: URL?,
        rule: BrowserRule?,
        isFocusedOnAddressBar: Bool,
        isRuleLookupComplete: Bool
    )

    case normal(app: NSRunningApplication)
    case browser(app: NSRunningApplication, info: BrowserInfo)

    var isUnresolvedWebsite: Bool {
        guard let info = getBrowserInfo() else { return false }
        return !info.isFocusedOnAddressBar && (info.url == nil || !info.isRuleLookupComplete)
    }

    /// Keep the app menu available while the previous website is unverified.
    func ruleMenuURL(reading: Bool) -> URL? {
        guard !reading, let info = getBrowserInfo(), info.isRuleLookupComplete else { return nil }
        return info.url
    }

    /// Continuous address editing is one switching context, but a deferred
    /// website-derived target cannot outlive the tab that supplied its rule.
    func authorizesSelection(in latest: AppKind?, hasAddressDefault: @autoclosure () -> Bool) -> Bool {
        guard isSameAppOrWebsite(with: latest, detectAddressBar: true) else { return false }
        guard let original = getBrowserInfo(), original.isFocusedOnAddressBar,
              let current = latest?.getBrowserInfo() else { return true }
        return (original.url == current.url && original.isRuleLookupComplete == current.isRuleLookupComplete)
            || hasAddressDefault()
    }

    func getId() -> String? {
        switch self {
        case let .normal(app):
            return app.bundleIdentifier
        case let .browser(app, info):
            if !info.isFocusedOnAddressBar, info.isRuleLookupComplete,
               let url = info.url,
               url != .newtab,
               let bundleId = app.bundleIdentifier,
               let addressId = info.rule?.id() ?? url.host
            {
                return "\(bundleId)_\(addressId)"
            } else {
                return nil
            }
        }
    }

    func getApp() -> NSRunningApplication {
        switch self {
        case let .normal(app):
            return app
        case let .browser(app, _):
            return app
        }
    }

    func getBrowserInfo() -> BrowserInfo? {
        switch self {
        case .normal:
            return nil
        case let .browser(_, info):
            return info
        }
    }

    func isSameAppOrWebsite(with otherKind: AppKind?, detectAddressBar: Bool = false) -> Bool {
        guard let otherKind = otherKind else { return false }
        guard getApp() == otherKind.getApp() else { return false }

        switch (getBrowserInfo(), otherKind.getBrowserInfo()) {
        case (nil, nil):
            return true
        case let (current?, previous?):
            if detectAddressBar,
               current.isFocusedOnAddressBar != previous.isFocusedOnAddressBar
            {
                return false
            }

            // While the address bar stays focused, URL changes reflect omnibox
            // edits or suggestions rather than navigation; treating them as
            // navigation switches input sources mid-composition (issue #99).
            if current.isFocusedOnAddressBar,
               previous.isFocusedOnAddressBar
            {
                return true
            }

            return current.url == previous.url
                && current.isRuleLookupComplete == previous.isRuleLookupComplete
        default:
            return false
        }
    }
}

// MARK: - From

extension AppKind {
    static func makeBrowserInfo(
        url: URL?,
        rule: BrowserRule?,
        isFocusedOnAddressBar: Bool,
        isRuleLookupComplete: Bool = true
    ) -> BrowserInfo {
        // A temporary URL read failure is still a browser context. Falling back
        // to normal would read/write the app-wide cache for an unknown website.
        return (
            url: url,
            rule: rule,
            isFocusedOnAddressBar: isFocusedOnAddressBar,
            isRuleLookupComplete: isRuleLookupComplete
        )
    }
}
