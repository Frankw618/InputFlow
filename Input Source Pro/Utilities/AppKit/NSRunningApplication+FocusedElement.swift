import AXSwift
import Cocoa

extension NSRunningApplication {
    @MainActor
    func focusedUIElement(preferencesVM: PreferencesVM?) -> UIElement? {
        return focuedUIElement(application: getApplication(preferencesVM: preferencesVM))
    }

    @MainActor
    func focuedUIElement(application: Application?) -> UIElement? {
        if let application = application {
            return try? application.attribute(.focusedUIElement)
        } else {
            return nil
        }
    }

    @MainActor
    func getApplication(preferencesVM: PreferencesVM?) -> Application? {
        if let preferencesVM = preferencesVM,
           processIdentifier != ProcessInfo.processInfo.processIdentifier,
           preferencesVM.preferences.isEnhancedModeEnabled,
           preferencesVM.permissionsVM.isAccessibilityEnabled,
           !NSApplication.isFloatingApp(bundleIdentifier)
        {
            let application = Application(self)
            if let application { AXUIElementSetMessagingTimeout(application.element, 0.1) }
            return application
        } else {
            return nil
        }
    }
}
