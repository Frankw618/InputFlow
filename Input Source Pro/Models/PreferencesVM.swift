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
    var preferences: Preferences

    let permissionsVM: PermissionsVM

    let appKeyboardCache = AppKeyboardCache()

    let runtimeRuleChangeNotifier = RuntimeRuleChangeNotifier()

    var runtimeRuleChanges: AnyPublisher<Void, Never> {
        runtimeRuleChangeNotifier.changes
    }

    let container: NSPersistentContainer
    lazy var browserRuleLookupCache = BrowserRuleLookupCache(context: container.viewContext)
    private(set) var startupError: Error?

    let versionStr = Bundle.main.shortVersion

    let buildStr = String(Bundle.main.buildVersion)

    init(
        permissionsVM: PermissionsVM, preferences: Preferences = Preferences(),
        loadStore: (NSPersistentContainer) throws -> Void = { try InputFlowStorage.loadStore(in: $0) }
    ) {
        self.permissionsVM = permissionsVM
        self.preferences = preferences
        container = NSPersistentContainer(name: "Main")
        do {
            try loadStore(container)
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
    static func observedBrowser(
        for bundleIdentifier: String?, trusted: Bool, preferences: Preferences
    ) -> Browser? {
        guard trusted, let bundleIdentifier, let browser = Browser(rawValue: bundleIdentifier),
              preferences[browser] else { return nil }
        return browser
    }

    static func filterApps(_ apps: [NSRunningApplication]) -> [NSRunningApplication] {
        apps.filter {
            guard let id = $0.bundleIdentifier else { return false }
            return $0.activationPolicy == .regular || NSApplication.isFloatingApp(id)
        }
    }
}

struct Preferences {
    private enum Key {
        static let prevInstalledBuildVersion = "prevInstalledBuildVersion"
        static let isMenuBarIconHidden = "isMenuBarIconHidden"
        static let isRestorePreviouslyUsedInputSource = "isRestorePreviouslyUsedInputSource"
        static let systemWideDefaultKeyboardId = "systemWideDefaultKeyboardId"
        static let browserAddressDefaultKeyboardId = "browserAddressDefaultKeyboardId"
    }

    private let defaults: UserDefaults

    @UserDefault var prevInstalledBuildVersion: Int
    // Local presentation only. Importing settings must not hide the app.
    @UserDefault var isMenuBarIconHidden: Bool
    @UserDefault var isRestorePreviouslyUsedInputSource: Bool
    @UserDefault var systemWideDefaultKeyboardId: String
    @UserDefault var browserAddressDefaultKeyboardId: String

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func preference<T>(_ key: String, _ value: T) -> UserDefault<T> {
            UserDefault(wrappedValue: value, key, userDefaults: defaults)
        }
        _prevInstalledBuildVersion = preference(Key.prevInstalledBuildVersion, 0)
        _isMenuBarIconHidden = preference(Key.isMenuBarIconHidden, false)
        _isRestorePreviouslyUsedInputSource = preference(Key.isRestorePreviouslyUsedInputSource, false)
        _systemWideDefaultKeyboardId = preference(Key.systemWideDefaultKeyboardId, "")
        _browserAddressDefaultKeyboardId = preference(Key.browserAddressDefaultKeyboardId, "")
    }

    subscript(browser: Browser) -> Bool {
        get { defaults.bool(forKey: browser.preferenceKey) }
        set { defaults.set(newValue, forKey: browser.preferenceKey) }
    }
}
