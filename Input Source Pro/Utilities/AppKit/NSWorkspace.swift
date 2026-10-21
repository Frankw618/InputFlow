import AppKit

extension NSWorkspace {
    func openAccessibilityPreferences() {
        open(
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        )
    }

}
