import AppKit
import AXSwift

extension NSRunningApplication {
    var ruleDisplayName: String {
        if NSApplication.isSpotlightApp(bundleIdentifier) { return "Spotlight" }
        return localizedName ?? bundleIdentifier ?? description
    }

    /// Chrome may defer its web AX tree until an accessibility client attaches.
    /// Called only after the user enabled this browser and granted permission.
    func enableChromeAccessibilityIfNeeded() {
        guard bundleIdentifier == Browser.Chrome.rawValue, let application = Application(self) else { return }
        AXUIElementSetMessagingTimeout(application.element, 0.1)
        let attribute = "AXEnhancedUserInterface"
        guard (try? application.attributeIsSettable(attribute)) == true else { return }
        if let enabled: Bool = try? application.attribute(attribute), enabled { return }
        try? application.setAttribute(attribute, value: true)
    }
}
