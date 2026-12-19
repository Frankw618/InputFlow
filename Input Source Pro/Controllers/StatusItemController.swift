import Cocoa
import Combine

@MainActor
class StatusItemController {
    let cursorLagFixModel: CursorLagFixModel
    let cursorServiceRecoveryModel: CursorServiceRecoveryModel
    let loginItemModel: LoginItemModel
    let settingsImportCoordinator: SettingsImportCoordinator
    let navigationVM: NavigationVM
    let permissionsVM: PermissionsVM
    let preferencesVM: PreferencesVM
    let applicationVM: ApplicationVM
    let inputSourceVM: InputSourceVM

    var statusItem: NSStatusItem?
    var onPreferencesClosed: (() -> Void)?
    private var visibilitySubscription: AnyCancellable?

    var addRuleMenu: NSMenuItem? {
        guard let app = applicationVM.appKind?.getApp() else { return nil }
        let sources = InputSource.sources
        let selection = RuleMenuSelection(
            changes: preferencesVM.runtimeRuleChanges,
            inputSourceKeyPath: \AppRule.inputSourceId,
            lookup: { [preferencesVM] in preferencesVM.getAppCustomization(app: app) },
            resolveSourceID: Self.sourceResolver(in: sources)
        )

        var items: [NSMenuItem] = [
            AppRuleMenuItem(app: app, preferencesVM: preferencesVM, inputSourceVM: inputSourceVM, inputSource: nil, selection: selection),
            NSMenuItem.separator(),
        ]

        items[0].toolTip = "Default Keyboard Tooltip".i18n()

        items += sources.map {
            AppRuleMenuItem(app: app, preferencesVM: preferencesVM, inputSourceVM: inputSourceVM, inputSource: $0, selection: selection)
        }

        items
            .filter { (($0 as? AppRuleMenuItem) != nil) ? true : false }
            .enumerated()
            .forEach { index, item in
                if index < 10 {
                    item.keyEquivalent = "\(index)"
                    item.keyEquivalentModifierMask = .command
                }
            }

        let menu = NSMenuItem(
            title: String(format: "Default Keyboard for %@".i18n(), app.ruleDisplayName),
            submenuItems: items
        )

        menu.toolTip = app.bundleIdentifier

        return menu
    }

    var addBrowserRuleMenu: NSMenuItem? {
        guard let appKind = applicationVM.appKind,
              let browserInfo = appKind.getBrowserInfo(),
              let browserURL = browserInfo.url,
              let host = browserURL.host
        else { return nil }

        let app = appKind.getApp()
        let sources = InputSource.sources
        let selection = RuleMenuSelection(
            changes: preferencesVM.runtimeRuleChanges,
            inputSourceKeyPath: \BrowserRule.inputSourceId,
            lookup: { [preferencesVM] in preferencesVM.getBrowserRule(url: browserURL) },
            resolveSourceID: Self.sourceResolver(in: sources)
        )

        var items: [NSMenuItem] = [
            BrowserRuleMenuItem(
                app: app,
                url: browserURL,
                preferencesVM: preferencesVM,
                inputSourceVM: inputSourceVM,
                inputSource: nil,
                selection: selection
            ),
            NSMenuItem.separator(),
        ]

        items[0].toolTip = "Default Keyboard Tooltip".i18n()

        items += sources.map {
            BrowserRuleMenuItem(
                app: app,
                url: browserURL,
                preferencesVM: preferencesVM,
                inputSourceVM: inputSourceVM,
                inputSource: $0,
                selection: selection
            )
        }

        items
            .filter { (($0 as? BrowserRuleMenuItem) != nil) ? true : false }
            .enumerated()
            .forEach { index, item in
                if index < 10 {
                    item.keyEquivalent = "\(index)"
                    item.keyEquivalentModifierMask = .command
                }
            }

        return NSMenuItem(
            title: String(format: "Default Keyboard for %@".i18n(), host),
            submenuItems: items
        )
    }

    private static func sourceResolver(in sources: [InputSource]) -> (String?) -> String? {
        let identifiers = sources.map { (sourceID: $0.id, inputModeID: $0.inputModeID) }
        return { rawID in
            guard let rawID, !rawID.isEmpty,
                  let index = InputSource.resolvedSourceIndex(rawID, in: identifiers) else { return nil }
            return sources[index].persistentIdentifier
        }
    }

    var settingsMenu: NSMenuItem? {
        NSMenuItem(
            title: "Preferences".i18n() + "...",
            target: self,
            action: #selector(openPreferences),
            keyEquivalent: ","
        )
    }

    var menu: NSMenu {
        let menu = NSMenu()

        let items = [
            NSMenuItem(title: "InputFlow".i18n(), action: nil, keyEquivalent: ""),
            addBrowserRuleMenu ?? addRuleMenu,
            NSMenuItem.separator(),
            settingsMenu,
            NSMenuItem.separator(),
            NSMenuItem(
                title: "Quit".i18n(),
                action: #selector(NSApplication.shared.terminate(_:)),
                keyEquivalent: "q"
            ),
        ]
        .compactMap { $0 }

        items.forEach { menu.addItem($0) }

        return menu
    }

    lazy var preferencesWindowController = PreferencesWindowController(
        navigationVM: self.navigationVM,
        permissionsVM: self.permissionsVM,
        preferencesVM: self.preferencesVM,
        cursorLagFixModel: self.cursorLagFixModel,
        cursorServiceRecoveryModel: self.cursorServiceRecoveryModel,
        loginItemModel: self.loginItemModel,
        settingsImportCoordinator: self.settingsImportCoordinator,
        didClose: { [weak self] in self?.onPreferencesClosed?() }
    )

    init(
        navigationVM: NavigationVM,
        permissionsVM: PermissionsVM,
        preferencesVM: PreferencesVM,
        applicationVM: ApplicationVM,
        inputSourceVM: InputSourceVM,
        cursorLagFixModel: CursorLagFixModel,
        cursorServiceRecoveryModel: CursorServiceRecoveryModel,
        loginItemModel: LoginItemModel,
        settingsImportCoordinator: SettingsImportCoordinator
    ) {
        self.cursorLagFixModel = cursorLagFixModel
        self.cursorServiceRecoveryModel = cursorServiceRecoveryModel
        self.loginItemModel = loginItemModel
        self.settingsImportCoordinator = settingsImportCoordinator
        self.navigationVM = navigationVM
        self.permissionsVM = permissionsVM
        self.preferencesVM = preferencesVM
        self.applicationVM = applicationVM
        self.inputSourceVM = inputSourceVM

        // Keep the original icon in the standard single-icon slot.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.button?.image = NSImage(named: "MenuBarIcon")
        statusItem?.button?.image?.size = NSSize(width: 16, height: 16)
        statusItem?.button?.image?.isTemplate = true
        statusItem?.button?.setAccessibilityLabel("InputFlow")
        statusItem?.button?.toolTip = "InputFlow"
        statusItem?.button?.target = self
        statusItem?.button?.action = #selector(displayMenu)

        visibilitySubscription = preferencesVM.$preferences
            .map(\.isMenuBarIconHidden)
            .removeDuplicates()
            .sink { [weak self] isHidden in
                // Keep the item and the switching services alive while hidden.
                self?.statusItem?.isVisible = !isHidden
            }
    }

    @objc func displayMenu() {
        // https://stackoverflow.com/a/57612963
        statusItem?.menu = menu
        statusItem?.button?.performClick(nil)
        statusItem?.menu = nil
    }

    @objc func openPreferences() {
        NSApp.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        preferencesWindowController.showPreferences()
    }
}
