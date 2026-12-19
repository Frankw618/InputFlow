import AppKit
import AXSwift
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

    var permissionsVM: PermissionsVM

    var cancelBag = CancelBag()

    var appKeyboardCache = AppKeyboardCache()

    let runtimeRuleChangeNotifier = RuntimeRuleChangeNotifier()

    var runtimeRuleChanges: AnyPublisher<Void, Never> {
        runtimeRuleChangeNotifier.changes
    }

    let container: NSPersistentContainer
    lazy var browserRuleLookupCache = BrowserRuleLookupCache(context: container.viewContext)
    private(set) var startupError: Error?
    private(set) var legacyRuleMigrationResult: LegacyRuleMigration.Result?

    let versionStr = Bundle.main.displayVersion

    let buildStr = "\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")"

    init(permissionsVM: PermissionsVM) {
        self.permissionsVM = permissionsVM
        container = NSPersistentContainer(name: "Main")
        do {
            try InputFlowStorage.loadStore(in: container)
            legacyRuleMigrationResult = try LegacyRuleMigration.migrateIfNeeded(into: container.viewContext)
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
    func getBrowserURL(_ bundleIdentifier: String?, application: Application?) -> URL? {
        Self.browserURL(
            for: bundleIdentifier,
            isAccessibilityEnabled: permissionsVM.isAccessibilityEnabled,
            isEnabled: { $0.isEnabled(in: preferences) },
            readURL: { browser in
                guard let application,
                      let focusedWindow: UIElement = try? application.attribute(.focusedWindow)
                else { return nil }
                return browser.getCurrentTabURL(focusedWindow: focusedWindow)
            }
        )
    }

    static func browserURL(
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

        static let isEnableURLSwitchForSafari = "isEnableURLSwitchForSafari"
        static let isEnableURLSwitchForSafariTechnologyPreview = "isEnableURLSwitchForSafariTechnologyPreview"
        static let isEnableURLSwitchForChrome = "isEnableURLSwitchForChrome"
        static let isEnableURLSwitchForChromium = "isEnableURLSwitchForChromium"
        static let isEnableURLSwitchForArc = "isEnableURLSwitchForArc"
        static let isEnableURLSwitchForEdge = "isEnableURLSwitchForEdge"
        static let isEnableURLSwitchForBrave = "isEnableURLSwitchForBrave"
        static let isEnableURLSwitchForBraveBeta = "isEnableURLSwitchForBraveBeta"
        static let isEnableURLSwitchForBraveNightly = "isEnableURLSwitchForBraveNightly"
        static let isEnableURLSwitchForVivaldi = "isEnableURLSwitchForVivaldi"
        static let isEnableURLSwitchForOpera = "isEnableURLSwitchForOpera"
        static let isEnableURLSwitchForThorium = "isEnableURLSwitchForThorium"
        static let isEnableURLSwitchForFirefox = "isEnableURLSwitchForFirefox"
        static let isEnableURLSwitchForFirefoxDeveloperEdition = "isEnableURLSwitchForFirefoxDeveloperEdition"
        static let isEnableURLSwitchForFirefoxNightly = "isEnableURLSwitchForFirefoxNightly"
        static let isEnableURLSwitchForZen = "isEnableURLSwitchForZen"
        static let isEnableURLSwitchForDia = "isEnableURLSwitchForDia"
        static let isEnableURLSwitchForHelium = "isEnableURLSwitchForHelium"
    }

    init() {}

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

    @UserDefault(Preferences.Key.isEnableURLSwitchForSafari)
    var isEnableURLSwitchForSafari = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForSafariTechnologyPreview)
    var isEnableURLSwitchForSafariTechnologyPreview = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForChrome)
    var isEnableURLSwitchForChrome = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForChromium)
    var isEnableURLSwitchForChromium = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForArc)
    var isEnableURLSwitchForArc = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForEdge)
    var isEnableURLSwitchForEdge = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForBrave)
    var isEnableURLSwitchForBrave = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForBraveBeta)
    var isEnableURLSwitchForBraveBeta = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForBraveNightly)
    var isEnableURLSwitchForBraveNightly = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForVivaldi)
    var isEnableURLSwitchForVivaldi = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForOpera)
    var isEnableURLSwitchForOpera = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForThorium)
    var isEnableURLSwitchForThorium = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForFirefox)
    var isEnableURLSwitchForFirefox = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForFirefoxDeveloperEdition)
    var isEnableURLSwitchForFirefoxDeveloperEdition = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForFirefoxNightly)
    var isEnableURLSwitchForFirefoxNightly = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForZen)
    var isEnableURLSwitchForZen = false
    
    @UserDefault(Preferences.Key.isEnableURLSwitchForDia)
    var isEnableURLSwitchForDia = false

    @UserDefault(Preferences.Key.isEnableURLSwitchForHelium)
    var isEnableURLSwitchForHelium = false
}

extension Preferences {
    var shortVersion: String { Bundle.main.shortVersion }

    var buildVersion: Int { Bundle.main.buildVersion }
}

extension PreferencesVM {
    var systemWideDefaultKeyboard: InputSource? {
        return InputSource.resolvePersistedIdentifier(preferences.systemWideDefaultKeyboardId)
    }

    var browserAddressDefaultKeyboard: InputSource? {
        return InputSource.resolvePersistedIdentifier(preferences.browserAddressDefaultKeyboardId)
    }
}

extension PreferencesVM {
    func needDisplayEnhancedModePrompt(bundleIdentifier: String?) -> Bool {
        NSApplication.isFloatingApp(bundleIdentifier) && !preferences.isEnhancedModeEnabled
    }
}
