import AppKit

extension NSApplication {
    // macOS 27 hosts Spotlight in Siri AI. Keep the legacy rule alias.
    static let spotlightBundleIdentifiers = ["com.apple.Spotlight", "com.apple.campo"]
    private static let floatingBundleIDs = Set(spotlightBundleIdentifiers + [
        "com.runningwithcrayons.Alfred",
        "at.obdev.LaunchBar",
        "com.raycast.macos",
        "com.googlecode.iterm2",
        "com.xunyong.hapigo",
        "com.hezongyidev.Bob",
        "com.ripperhe.Bob",
        "org.yuanli.utools",
        "com.1password.1password",
        "com.eusoft.eudic",
        "com.eusoft.eudic.LightPeek",
        "com.contextsformac.Contexts",
    ])

    static func isSpotlightApp(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(spotlightBundleIdentifiers.contains) ?? false
    }

    static func isFloatingApp(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(floatingBundleIDs.contains) ?? false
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
