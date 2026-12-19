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
        let restore = globalRestore ?? preferences.isRestorePreviouslyUsedInputSource
        var applicationPolicies: [String: (restores: Bool, usesDefault: Bool)] = [:]
        func applicationPolicy(_ bundleID: String) -> (restores: Bool, usesDefault: Bool) {
            if let cached = applicationPolicies[bundleID] { return cached }
            let rule = getAppCustomization(bundleId: bundleID)
            let policy = (restores: rule?.doRestoreKeyboard == true, usesDefault: rule?.doNotRestoreKeyboard == true)
            applicationPolicies[bundleID] = policy
            return policy
        }
        if globalRestore != nil {
            appKeyboardCache.pruneGlobalPolicy { key, context in
                let app = applicationPolicy(context.bundleID)
                return (context.websiteURL != nil || key == context.bundleID) && Self.shouldRestoreKeyboard(
                    global: restore, appRestores: app.restores, appUsesDefault: app.usesDefault,
                    websiteStrategy: context.websiteRestoreStrategy
                )
            }
            return
        }
        var validatedWebsites: [(key: String, strategy: KeyboardRestoreStrategy?)] = []
        appKeyboardCache.prune(
            keepingApplications: { key, context in
                let app = applicationPolicy(context.bundleID)
                return key == context.bundleID && Self.shouldRestoreKeyboard(
                    global: restore,
                    appRestores: app.restores,
                    appUsesDefault: app.usesDefault,
                    websiteStrategy: nil
                )
            },
            keepingWebsites: { key, context in
                guard let url = context.websiteURL else { return true }
                let websiteLookup = getBrowserRuleResult(url: url)
                guard websiteLookup.isComplete else { return nil }
                let app = applicationPolicy(context.bundleID)
                let websiteRule = websiteLookup.rule
                validatedWebsites.append((key, websiteRule?.keyboardRestoreStrategy))
                let expectedKey = (websiteRule?.id() ?? url.host).map { context.bundleID + "_" + $0 }
                    ?? context.bundleID
                return key == expectedKey && Self.shouldRestoreKeyboard(
                    global: restore,
                    appRestores: app.restores,
                    appUsesDefault: app.usesDefault,
                    websiteStrategy: websiteRule?.keyboardRestoreStrategy
                )
            }
        )
        for value in validatedWebsites {
            appKeyboardCache.refreshWebsitePolicy(for: value.key, strategy: value.strategy)
        }
    }

    func cacheKeyboardFor(_ appKind: AppKind, keyboard: InputSource) {
        // A context that does not restore history has no use for a default
        // source lookup (including a fresh enumeration of enabled input sources).
        guard appNeedCacheKeyboard(appKind) else {
            appKeyboardCache.remove(appKind)
            return
        }
        let defaultKeyboard = getAppDefaultKeyboard(appKind)

        if defaultKeyboard?.persistentIdentifier != keyboard.persistentIdentifier {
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
        guard !appKind.isUnresolvedWebsite, appNeedCacheKeyboard(appKind) else { return nil }
        return appKeyboardCache.retrieveValidated(appKind)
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
