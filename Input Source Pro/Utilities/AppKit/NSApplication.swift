import AppKit

// MARK: - isFloatingApp

private let floatingAppIdentifier: [(
    identifier: String,
    maxWindowLayer: Int,
    isSpotlightLikeApp: Bool,
    isValid: (((windowLayer: Int?, windowBounds: CGRect?)) -> Bool)?
)] = [
    ("com.apple.Spotlight", 30, true, nil),
    // macOS 27 hosts Spotlight in Siri AI.
    ("com.apple.campo", 30, true, nil),
    ("com.runningwithcrayons.Alfred", 30, true, nil),
    ("at.obdev.LaunchBar", 30, true, nil),
    ("com.raycast.macos", 30, true, nil),
    ("com.googlecode.iterm2", 30, false, nil),
    ("com.xunyong.hapigo", 30, true, nil),
    ("com.hezongyidev.Bob", 30, false, nil),
    ("com.ripperhe.Bob", 30, false, nil),
    ("org.yuanli.utools", 30, false, nil),
    ("com.1password.1password", 1000, true, nil),
    // Eudic's menu-bar quick search is hosted by its main process, while
    // the separately installed LightPeek still has its own identity.
    ("com.eusoft.eudic", 1000, false, nil),
    ("com.eusoft.eudic.LightPeek", 1000, true, nil),
    ("com.contextsformac.Contexts", 1000, true, { $0.windowLayer != 20 }),
]

extension NSApplication {
    static let spotlightBundleIdentifiers = ["com.apple.Spotlight", "com.apple.campo"]

    static func isSpotlightApp(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier = bundleIdentifier else { return false }
        return spotlightBundleIdentifiers.contains(bundleIdentifier)
    }

    static func isFloatingApp(_ bundleIdentifier: String?, windowLayer: Int? = nil, windowBounds: CGRect? = nil) -> Bool {
        guard let bundleIdentifier = bundleIdentifier else { return false }

        return floatingAppIdentifier.contains {
            guard $0.0 == bundleIdentifier else { return false }
            guard let windowLayer = windowLayer else { return true }
            guard windowLayer < $0.1, windowLayer > 0 else { return false }

            return $0.isValid?((windowLayer, windowBounds)) ?? true
        }
    }

    static func isSpotlightLikeApp(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier = bundleIdentifier else { return false }

        return floatingAppIdentifier.contains(where: { $0.isSpotlightLikeApp && $0.identifier == bundleIdentifier })
    }

    static func isBrowser(_ app: NSRunningApplication) -> Bool {
        return getBrowser(app) != nil
    }

    static func getBrowser(_ app: NSRunningApplication) -> Browser? {
        if let bundleIdentifier = app.bundleIdentifier,
           let browser = Browser(rawValue: bundleIdentifier)
        {
            return browser
        } else {
            return nil
        }
    }
}

// Query current registrations so newly installed browsers are visible without
// restarting InputFlow. There is no need to enumerate deprecated URL handlers.
extension NSApplication {
    static func isBrowserInstalled(_ bundleIdentifier: String) -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }
}
