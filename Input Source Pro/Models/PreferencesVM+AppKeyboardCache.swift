import AppKit

extension PreferencesVM {
    static func shouldRestoreKeyboard(
        global: Bool,
        appRestores: Bool,
        appUsesDefault: Bool,
        websiteStrategy: KeyboardRestoreStrategy?
    ) -> Bool {
        if let websiteStrategy { return websiteStrategy == .RestorePreviouslyUsedOne }
        return global ? !appUsesDefault : appRestores
    }

    func appNeedCacheKeyboard(_ appKind: AppKind) -> Bool {
        let appRule = getAppCustomization(app: appKind.getApp())
        return Self.shouldRestoreKeyboard(
            global: preferences.isRestorePreviouslyUsedInputSource,
            appRestores: appRule?.doRestoreKeyboard == true,
            appUsesDefault: appRule?.doNotRestoreKeyboard == true,
            websiteStrategy: appKind.getBrowserInfo()?.rule?.keyboardRestoreStrategy
        )
    }

    func pruneKeyboardCache(globalRestore: Bool? = nil) {
        appKeyboardCache.prune { key, context in
            let websiteLookup = context.websiteURL.map { getBrowserRuleResult(url: $0) } ?? .noMatch
            guard websiteLookup.isComplete else { return nil }
            let appRule = getAppCustomization(bundleId: context.bundleID)
            let websiteRule = websiteLookup.rule
            let expectedKey: String
            if let url = context.websiteURL, let websiteID = websiteRule?.id() ?? url.host {
                expectedKey = context.bundleID + "_" + websiteID
            } else {
                expectedKey = context.bundleID
            }
            return key == expectedKey && Self.shouldRestoreKeyboard(
                global: globalRestore ?? preferences.isRestorePreviouslyUsedInputSource,
                appRestores: appRule?.doRestoreKeyboard == true,
                appUsesDefault: appRule?.doNotRestoreKeyboard == true,
                websiteStrategy: websiteRule?.keyboardRestoreStrategy
            )
        }
    }

    func cacheKeyboardFor(_ appKind: AppKind, keyboard: InputSource) {
        let defaultKeyboard = getAppDefaultKeyboard(appKind)

        if appNeedCacheKeyboard(appKind),
           defaultKeyboard?.persistentIdentifier != keyboard.persistentIdentifier
        {
            appKeyboardCache.save(appKind, keyboard: keyboard)
        } else {
            appKeyboardCache.remove(appKind)
        }
    }

    func removeKeyboardCacheFor(bundleId: String) {
        appKeyboardCache.remove(byBundleId: bundleId)
    }

    func clearKeyboardCache() {
        appKeyboardCache.clear()
    }

    enum AppAutoSwitchKeyboardStatus {
        case cached(InputSource), specified(InputSource)

        var inputSource: InputSource {
            switch self {
            case let .cached(i): return i
            case let .specified(i): return i
            }
        }
    }

    func getAppAutoSwitchKeyboard(
        _ appKind: AppKind
    ) -> AppAutoSwitchKeyboardStatus? {
        // A transient AX read failure does not mean that navigation selected
        // the browser's app-wide default or its unrelated app-level history.
        guard !appKind.isUnresolvedWebsite else { return nil }

        if let cachedKeyboard = getAppCachedKeyboard(appKind) {
            return .cached(cachedKeyboard)
        }

        if let defaultKeyboard = getAppDefaultKeyboard(appKind) {
            return .specified(defaultKeyboard)
        }

        return nil
    }

    func getAppCachedKeyboard(_ appKind: AppKind) -> InputSource? {
        guard appNeedCacheKeyboard(appKind) else { return nil }
        return appKeyboardCache.retrieve(appKind)
    }

    func getAppDefaultKeyboard(_ appKind: AppKind) -> InputSource? {
        if appKind.getBrowserInfo()?.isFocusedOnAddressBar == true,
           let browserAddressKeyboard = browserAddressDefaultKeyboard
        {
            return browserAddressKeyboard
        }

        if let inputSource = appKind.getBrowserInfo()?.rule?.forcedKeyboard {
            return inputSource
        }

        return getAppCustomization(app: appKind.getApp())?.forcedKeyboard ?? systemWideDefaultKeyboard
    }
}
