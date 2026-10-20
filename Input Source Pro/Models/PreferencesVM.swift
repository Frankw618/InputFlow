import AppKit
import AXSwift
import Combine
import CoreData
import LaunchAtLogin

@MainActor
final class RuntimeRuleChangeNotifier: ObservableObject {
    @Published private(set) var version = 0

    var changes: AnyPublisher<Void, Never> {
        $version
            .dropFirst()
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    func notify() {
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

    let versionStr = Bundle.main.displayVersion

    let buildStr = "\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")"

    init(permissionsVM: PermissionsVM) {
        self.permissionsVM = permissionsVM
        container = NSPersistentContainer(name: "Main")
        container.loadPersistentStores { _, error in
            if let error = error {
                print("Core Data 'Main' failed to load: \(error.localizedDescription)")
            }
        }

        $preferences
            .map(\.isLaunchAtLogin)
            .removeDuplicates()
            .sink { LaunchAtLogin.isEnabled = $0 }
            .store(in: cancelBag)

        if preferences.prevInstalledBuildVersion == 0 {
            for filterApp in filterApps(NSWorkspace.shared.runningApplications) {
                addAppCustomization(filterApp)
            }
        }

        cleanRemovedAppCustomizationIfNeed()
        update { $0.migrateCJKVFixStrategyIfNeed() }
    }

    func update(_ change: (inout Preferences) -> Void) {
        var draft = preferences

        change(&draft)

        preferences = draft
    }

    func notifyRuntimeRulesChanged() {
        runtimeRuleChangeNotifier.notify()
    }

    @discardableResult
    func saveContext(_ callback: (() -> Void)? = nil) -> Bool {
        if let callback = callback {
            callback()
        }

        return save()

        func save() -> Bool {
            do {
                try container.viewContext.save()
                return true
            } catch {
                print("saveAppCustomization error: \(error.localizedDescription)")
                return false
            }
        }
    }
}

enum CJKVFixStrategy: String, CaseIterable, Codable, Equatable, Identifiable {
    case previousInputSourceShortcut
    case temporaryInputWindow // Adapted from https://github.com/laishulu/macism

    var id: String { rawValue }

    static let defaultStrategy: CJKVFixStrategy = .previousInputSourceShortcut

    var name: String {
        switch self {
        case .temporaryInputWindow:
            return "CJKV Fix Method Switching Focus".i18n()
        case .previousInputSourceShortcut:
            return "CJKV Fix Method Shortcut Simulation".i18n()
        }
    }

    var explanation: String {
        switch self {
        case .temporaryInputWindow:
            return "CJKV Fix Method Switching Focus Description".i18n()
        case .previousInputSourceShortcut:
            return "CJKV Fix Method Shortcut Simulation Description".i18n()
        }
    }
}

extension PreferencesVM {
    func getBrowserURL(_ bundleIdentifier: String?, application: Application?) -> URL? {
        guard
            permissionsVM.isAccessibilityEnabled,
            let bundleIdentifier = bundleIdentifier,
            let browser = Browser(rawValue: bundleIdentifier)
        else { return nil }

        switch browser {
        case .Safari:
            guard preferences.isEnableURLSwitchForSafari else { return nil }
        case .SafariTechnologyPreview:
            guard preferences.isEnableURLSwitchForSafariTechnologyPreview else { return nil }
        case .Chrome:
            guard preferences.isEnableURLSwitchForChrome else { return nil }
        case .Chromium:
            guard preferences.isEnableURLSwitchForChromium else { return nil }
        case .Arc:
            guard preferences.isEnableURLSwitchForArc else { return nil }
        case .Edge:
            guard preferences.isEnableURLSwitchForEdge else { return nil }
        case .Brave:
            guard preferences.isEnableURLSwitchForBrave else { return nil }
        case .BraveBeta:
            guard preferences.isEnableURLSwitchForBraveBeta else { return nil }
        case .BraveNightly:
            guard preferences.isEnableURLSwitchForBraveNightly else { return nil }
        case .Vivaldi:
            guard preferences.isEnableURLSwitchForVivaldi else { return nil }
        case .Opera:
            guard preferences.isEnableURLSwitchForOpera else { return nil }
        case .Thorium:
            guard preferences.isEnableURLSwitchForThorium else { return nil }
        case .Firefox:
            guard preferences.isEnableURLSwitchForFirefox else { return nil }
        case .FirefoxDeveloperEdition:
            guard preferences.isEnableURLSwitchForFirefoxDeveloperEdition else { return nil }
        case .FirefoxNightly:
            guard preferences.isEnableURLSwitchForFirefoxNightly else { return nil }
        case .Zen:
            guard preferences.isEnableURLSwitchForZen else { return nil }
        case .Dia:
            guard preferences.isEnableURLSwitchForDia else { return nil }
        case .Helium:
            guard preferences.isEnableURLSwitchForHelium else { return nil }
        }

        if let application = application,
           let focusedWindow: UIElement = try? application.attribute(.focusedWindow),
           let url = browser.getCurrentTabURL(focusedWindow: focusedWindow)
        {
            return url
        } else {
            if browser == .Safari || browser == .SafariTechnologyPreview {
                return .newtab
            } else {
                return nil
            }
        }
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
        static let isEnhancedModeEnabled = "isDetectSpotlightLikeApp"
        static let isCJKVFixEnabled = "isCJKVFixEnabled"
        static let cJKVFixStrategy = "cJKVFixStrategy"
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
    var isLaunchAtLogin = LaunchAtLogin.isEnabled

    @UserDefault(Preferences.Key.isEnhancedModeEnabled)
    var isEnhancedModeEnabled = false

    @UserDefault(Preferences.Key.isCJKVFixEnabled)
    var isCJKVFixEnabled = false

    @UserDefault(Preferences.Key.cJKVFixStrategy)
    private var cJKVFixStrategyRaw = CJKVFixStrategy.defaultStrategy.rawValue

    var cJKVFixStrategy: CJKVFixStrategy {
        get { CJKVFixStrategy(rawValue: cJKVFixStrategyRaw) ?? CJKVFixStrategy.defaultStrategy }
        set { cJKVFixStrategyRaw = newValue.rawValue }
    }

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

extension Preferences {
    mutating func migrateCJKVFixStrategyIfNeed() {
        guard isCJKVFixEnabled,
              !Self.hasPersistentValue(forKey: Key.cJKVFixStrategy)
        else { return }

        cJKVFixStrategy = CJKVFixStrategy.defaultStrategy
    }

    private static func hasPersistentValue(forKey key: String) -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier,
              let domain = UserDefaults.standard.persistentDomain(forName: bundleIdentifier)
        else { return false }

        return domain[key] != nil
    }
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
    func activeCJKVFixStrategy(for app: NSRunningApplication? = nil) -> CJKVFixStrategy? {
        guard preferences.isEnhancedModeEnabled,
              preferences.isCJKVFixEnabled
        else { return nil }

        let strategy = preferences.cJKVFixStrategy

        if strategy == .temporaryInputWindow,
           NSApplication.isFloatingApp(app?.bundleIdentifier)
        {
            return nil
        }

        return strategy
    }

    func needDisplayEnhancedModePrompt(bundleIdentifier: String?) -> Bool {
        NSApplication.isFloatingApp(bundleIdentifier) && !preferences.isEnhancedModeEnabled
    }
}
