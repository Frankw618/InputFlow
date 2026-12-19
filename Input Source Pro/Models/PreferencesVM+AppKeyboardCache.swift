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

    /// Scoped to a single reducer action. History can change during that action,
    /// so only immutable policy values and the selectable source list are shared.
    @MainActor
    final class KeyboardDecision {
        private struct Policy {
            let restores: Bool
            let usesDefault: Bool
            let source: String?
        }

        private let preferencesVM: PreferencesVM
        private var policies: [String: Policy] = [:]
        private let readSources: () -> [InputSource]?
        private lazy var sources = readSources()
        var sourcesReady: Bool { sources?.isEmpty == false }

        init(_ preferencesVM: PreferencesVM,
             readSources: @escaping () -> [InputSource]? = { InputSource.selectableSources() }) {
            self.preferencesVM = preferencesVM
            self.readSources = readSources
        }

        private func policy(for app: AppKind) -> Policy {
            let bundle = app.getApp().bundleIdentifier
            if let bundle, let cached = policies[bundle] { return cached }
            let rule = preferencesVM.getAppCustomization(bundleId: bundle)
            let result = Policy(restores: rule?.doRestoreKeyboard == true,
                                usesDefault: rule?.doNotRestoreKeyboard == true,
                                source: rule?.inputSourceId)
            if let bundle { policies[bundle] = result }
            return result
        }

        private func shouldRestore(_ app: AppKind) -> Bool {
            let policy = policy(for: app)
            return PreferencesVM.shouldRestoreKeyboard(
                global: preferencesVM.preferences.isRestorePreviouslyUsedInputSource,
                appRestores: policy.restores, appUsesDefault: policy.usesDefault,
                websiteStrategy: app.getBrowserInfo()?.rule?.keyboardRestoreStrategy
            )
        }

        private func resolve(_ raw: String?) -> InputSource? {
            guard let raw, !raw.isEmpty, let sources else { return nil }
            return InputSource.resolvePersistedIdentifier(raw, in: sources)
        }

        private func defaultSource(_ app: AppKind) -> InputSource? {
            let preferences = preferencesVM.preferences
            if let browser = app.getBrowserInfo() {
                if browser.isFocusedOnAddressBar, let source = resolve(preferences.browserAddressDefaultKeyboardId) {
                    return source
                }
                if let source = resolve(browser.rule?.inputSourceId) { return source }
            }
            return resolve(policy(for: app).source) ?? resolve(preferences.systemWideDefaultKeyboardId)
        }

        func selection(for app: AppKind) -> AppAutoSwitchKeyboardStatus? {
            guard !app.isUnresolvedWebsite, !app.getApp().isTerminated, sourcesReady else { return nil }
            if shouldRestore(app), let source = resolve(preferencesVM.appKeyboardCache.validatedSourceID(app)) {
                return .cached(source)
            }
            return defaultSource(app).map(AppAutoSwitchKeyboardStatus.specified)
        }

        func remember(_ source: InputSource, for app: AppKind) {
            guard source.isIdentified, app.getId() != nil, sourcesReady else { return }
            let cache = preferencesVM.appKeyboardCache
            if shouldRestore(app), defaultSource(app) != source {
                cache.save(app, keyboard: source)
            } else {
                cache.remove(app)
            }
        }
    }
}
