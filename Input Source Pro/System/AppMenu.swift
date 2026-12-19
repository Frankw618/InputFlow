import Cocoa

@MainActor
enum AppMenu {
    static func make() -> NSMenu {
        let menu = NSMenu()
        let applicationName = ProcessInfo.processInfo.processName

        let applicationMenu = NSMenuItem()
        applicationMenu.submenu = NSMenu(title: applicationName)
        applicationMenu.submenu?.items = [
            NSMenuItem(title: String(format: "About %@".i18n(), applicationName), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""),
            NSMenuItem.separator(),
            NSMenuItem(title: "Preferences".i18n() + "...", action: #selector(AppDelegate.openPreferences), keyEquivalent: ","),
            NSMenuItem.separator(),
            NSMenuItem(title: String(format: "Hide %@".i18n(), applicationName), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"),
            NSMenuItem(title: "Hide Others".i18n(), target: NSApplication.shared, action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h", modifier: [.command, .option]),
            NSMenuItem(title: "Show All".i18n(), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: ""),
            NSMenuItem.separator(),
            NSMenuItem(title: String(format: "Quit %@".i18n(), applicationName), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ]
        applicationMenu.submenu?.items.first(where: { $0.keyEquivalent == "," })?.target = NSApplication.shared.delegate

        let fileMenu = NSMenuItem()
        fileMenu.submenu = NSMenu(title: "File".i18n())
        fileMenu.submenu?.items = [
            NSMenuItem(title: "Close".i18n(), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"),
        ]

        let editMenu = NSMenuItem()
        editMenu.submenu = NSMenu(title: "Edit".i18n())
        editMenu.submenu?.items = [
            NSMenuItem(title: "Undo".i18n(), action: Selector(("undo:")), keyEquivalent: "z"),
            NSMenuItem(title: "Redo".i18n(), action: Selector(("redo:")), keyEquivalent: "Z"),
            NSMenuItem.separator(),
            NSMenuItem(title: "Cut".i18n(), action: #selector(NSText.cut(_:)), keyEquivalent: "x"),
            NSMenuItem(title: "Copy".i18n(), action: #selector(NSText.copy(_:)), keyEquivalent: "c"),
            NSMenuItem(title: "Paste".i18n(), action: #selector(NSText.paste(_:)), keyEquivalent: "v"),
            NSMenuItem.separator(),
            NSMenuItem(title: "Select All".i18n(), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"),
        ]
        // Editing commands belong to the current text responder, not this menu.
        editMenu.submenu?.items.forEach { $0.target = nil }

        let windowMenu = NSMenuItem()
        windowMenu.submenu = NSMenu(title: "Window".i18n())
        windowMenu.submenu?.items = [
            NSMenuItem(title: "Minimize".i18n(), action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m"),
            NSMenuItem(title: "Zoom".i18n(), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: ""),
        ]

        menu.items = [applicationMenu, fileMenu, editMenu, windowMenu]
        return menu
    }
}
