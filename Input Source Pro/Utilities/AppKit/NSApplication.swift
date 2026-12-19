import AppKit

extension NSApplication {
    // macOS 27 hosts Spotlight in Siri AI. Keep the legacy rule alias.
    nonisolated static let spotlightBundleIdentifiers = ["com.apple.Spotlight", "com.apple.campo"]
    private nonisolated static let floatingBundleIDs = Set(spotlightBundleIdentifiers + [
        "com.hezongyidev.Bob",
        "com.eusoft.eudic",
        "com.eusoft.eudic.LightPeek",
    ])

    nonisolated static func isSpotlightApp(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(spotlightBundleIdentifiers.contains) ?? false
    }

    nonisolated static func isFloatingApp(_ bundleIdentifier: String?) -> Bool {
        bundleIdentifier.map(floatingBundleIDs.contains) ?? false
    }
}
