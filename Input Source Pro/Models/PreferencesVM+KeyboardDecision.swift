import AppKit

extension PreferencesVM {
    /// One source-list snapshot per reducer action. Only explicit defaults
    /// participate in selection. An empty rule falls through to the next one.
    @MainActor
    final class KeyboardDecision {
        private let preferencesVM: PreferencesVM
        private let readSources: () -> [InputSource]?
        private lazy var sources = readSources()
        var sourcesReady: Bool { sources?.isEmpty == false }

        init(_ preferencesVM: PreferencesVM,
             readSources: @escaping () -> [InputSource]? = { InputSource.selectableSources() }) {
            self.preferencesVM = preferencesVM
            self.readSources = readSources
        }

        private func resolve(_ raw: String?) -> InputSource? {
            guard let raw, !raw.isEmpty, let sources else { return nil }
            return InputSource.resolvePersistedIdentifier(raw, in: sources)
        }

        func selection(for app: AppKind) -> InputSource? {
            guard !app.isUnresolvedWebsite, !app.getApp().isTerminated, sourcesReady else { return nil }
            let preferences = preferencesVM.preferences
            if let browser = app.getBrowserInfo() {
                if browser.isFocusedOnAddressBar, let source = resolve(preferences.browserAddressDefaultKeyboardId) {
                    return source
                }
                if let source = resolve(browser.rule?.inputSourceId) { return source }
            }
            let rule = preferencesVM.getAppCustomization(app: app.getApp())
            return resolve(rule?.inputSourceId) ?? resolve(preferences.systemWideDefaultKeyboardId)
        }
    }
}
