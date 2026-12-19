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

    private var currentRuleMenu: NSMenuItem? {
        guard let context = applicationVM.appKind else { return nil }
        let app = context.getApp()
        guard !app.isTerminated, app.bundleIdentifier != nil else { return nil }
        if let url = context.ruleMenuURL(reading: applicationVM.awaitingBrowserPage), let host = url.host {
            return ruleMenu(for: app, name: host, sourceKey: \BrowserRule.inputSourceId,
                            lookup: { [preferencesVM] in preferencesVM.getBrowserRule(url: url) },
                            save: { [applicationVM, preferencesVM] source in
                                guard !app.isTerminated, applicationVM.appKind?.getApp() == app,
                                      applicationVM.appKind?.ruleMenuURL(reading: applicationVM.awaitingBrowserPage) == url
                                else { return false }
                                return preferencesVM.setBrowserInputSource(source, for: url)
                            })
        }
        let menu = ruleMenu(for: app, name: app.ruleDisplayName, sourceKey: \AppRule.inputSourceId,
                            lookup: { [preferencesVM] in preferencesVM.getAppCustomization(app: app) },
                            save: { [applicationVM, preferencesVM] source in
                                guard !app.isTerminated, applicationVM.appKind?.getApp() == app else { return false }
                                return preferencesVM.setForceKeyboard(for: app, source)
                            })
        menu.toolTip = app.bundleIdentifier
        return menu
    }

    private func ruleMenu<Rule: NSObject>(
        for app: NSRunningApplication, name: String,
        sourceKey: KeyPath<Rule, String?>,
        lookup: @escaping () -> Rule?, save: @escaping (String) -> Bool
    ) -> NSMenuItem {
        let sources = InputSource.sources
        let selection = RuleMenuSelection(
            changes: preferencesVM.runtimeRuleChanges, inputSourceKeyPath: sourceKey,
            lookup: lookup, resolveSourceID: InputSource.sourceResolver(in: sources)
        )
        let choices: [InputSource?] = [nil] + sources
        var items: [NSMenuItem] = []
        for (index, source) in choices.enumerated() {
            let item = RuleMenuItem(source: source, selection: selection) { [inputSourceVM] in
                guard save(source?.persistentIdentifier ?? ""), let source else { return }
                inputSourceVM.select(inputSource: source, app: app)
            }
            if index < 10 {
                item.keyEquivalent = String(index)
                item.keyEquivalentModifierMask = .command
            }
            items.append(item)
            if index == 0 {
                item.toolTip = "Default Keyboard Tooltip".i18n()
                items.append(.separator())
            }
        }
        return NSMenuItem(title: String(format: "Default Keyboard for %@".i18n(), name), submenuItems: items)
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
            currentRuleMenu,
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
        NSApplication.shared.activate()
        preferencesWindowController.showPreferences()
    }
}
