import AppKit
import Combine
import CoreData

@MainActor
final class RuntimeRuleChangeNotifier: ObservableObject {
    @Published private(set) var version = 0

    var changes: AnyPublisher<Void, Never> {
        $version
            .dropFirst()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    func notify(beforePublishing prepare: () -> Void = {}) {
        prepare()
        version += 1
    }
}

@MainActor
final class PreferencesVM: ObservableObject {
    @Published
    var preferences = Preferences()

    let permissionsVM: PermissionsVM

    let appKeyboardCache = AppKeyboardCache()

    let runtimeRuleChangeNotifier = RuntimeRuleChangeNotifier()

    var runtimeRuleChanges: AnyPublisher<Void, Never> {
        runtimeRuleChangeNotifier.changes
    }

    let container: NSPersistentContainer
    lazy var browserRuleLookupCache = BrowserRuleLookupCache(context: container.viewContext)
    private(set) var startupError: Error?

    let versionStr = Bundle.main.displayVersion

    let buildStr = "\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")"

    init(permissionsVM: PermissionsVM) {
        self.permissionsVM = permissionsVM
        container = NSPersistentContainer(name: "Main")
        do {
            try InputFlowStorage.loadStore(in: container)
            _ = try LegacyRuleMigration.migrateIfNeeded(into: container.viewContext)
        } catch {
            startupError = error
            return
        }

    }

    func update(_ change: (inout Preferences) -> Void) {
        var draft = preferences

        change(&draft)

        preferences = draft
    }

    func notifyRuntimeRulesChanged() {
        runtimeRuleChangeNotifier.notify {
            // Complete revision cleanup before any subscriber can revalidate
            // old history against the new rules. Import also uses this boundary.
            browserRuleLookupCache.invalidate()
            pruneKeyboardCache()
        }
    }

    var presentRuleWriteError: (Error) -> Void = { error in
        NSAlert(error: error).runModal()
    }

    @discardableResult
    func saveContext(_ change: () throws -> Void = {}) -> Bool {
        do {
            if try RuleStore.performChanges(in: container.viewContext, change) {
                notifyRuntimeRulesChanged()
            }
            return true
        } catch {
            browserRuleLookupCache.invalidate()
            presentRuleWriteError(error)
            return false
        }
    }
}

extension PreferencesVM {
    nonisolated static func browserURL(
        for bundleIdentifier: String?,
        isAccessibilityEnabled: Bool,
        isEnabled: (Browser) -> Bool,
        readURL: (Browser) -> URL?
    ) -> URL? {
        guard
            isAccessibilityEnabled,
            let bundleIdentifier,
            let browser = Browser(rawValue: bundleIdentifier),
            isEnabled(browser)
        else { return nil }

        // Failure to read Safari is not evidence of a new tab. Only explicit
        // internal URLs are normalized to .newtab by Browser.normalizedTabURL.
        return readURL(browser)
    }

    func filterApps(_ apps: [NSRunningApplication]) -> [NSRunningApplication] {
        let isDetectSpotlightLikeApp = preferences.isEnhancedModeEnabled

        return apps.filter { app in
            (isDetectSpotlightLikeApp && NSApplication.isFloatingApp(app.bundleIdentifier))
                || app.activationPolicy == .regular
        }
    }
}

struct Preferences {
    private enum Key {
        static let prevInstalledBuildVersion = "prevInstalledBuildVersion"
        static let isLaunchAtLogin = "isLaunchAtLogin"
        static let isMenuBarIconHidden = "isMenuBarIconHidden"
        static let isEnhancedModeEnabled = "isDetectSpotlightLikeApp"
        static let isRestorePreviouslyUsedInputSource = "isRestorePreviouslyUsedInputSource"
        static let systemWideDefaultKeyboardId = "systemWideDefaultKeyboardId"
        static let browserAddressDefaultKeyboardId = "browserAddressDefaultKeyboardId"
    }

    private let browserDefaults: UserDefaults

    init(browserDefaults: UserDefaults = .standard) {
        self.browserDefaults = browserDefaults
    }

    subscript(browser: Browser) -> Bool {
        get { browserDefaults.bool(forKey: browser.profile.key) }
        set { browserDefaults.set(newValue, forKey: browser.profile.key) }
    }

    @UserDefault(Preferences.Key.prevInstalledBuildVersion)
    var prevInstalledBuildVersion = 0

    @UserDefault(Preferences.Key.isLaunchAtLogin)
    // Retained for version-1 backup compatibility. The live control reads
    // SMAppService through LoginItemModel; launch never changes registration.
    var isLaunchAtLogin = false

    // Local presentation only; importing a settings backup must not hide the app.
    @UserDefault(Preferences.Key.isMenuBarIconHidden)
    var isMenuBarIconHidden = false

    @UserDefault(Preferences.Key.isEnhancedModeEnabled)
    var isEnhancedModeEnabled = false

    @UserDefault(Preferences.Key.isRestorePreviouslyUsedInputSource)
    var isRestorePreviouslyUsedInputSource = false

    @UserDefault(Preferences.Key.systemWideDefaultKeyboardId)
    var systemWideDefaultKeyboardId = ""

    @UserDefault(Preferences.Key.browserAddressDefaultKeyboardId)
    var browserAddressDefaultKeyboardId = ""
}

extension Preferences {
    var buildVersion: Int { Bundle.main.buildVersion }
}

extension PreferencesVM {
    static func needsEnhancedModePrompt(bundleIdentifier: String?, enabled: Bool, trusted: Bool) -> Bool {
        NSApplication.isFloatingApp(bundleIdentifier) && !(enabled && trusted)
    }
}
