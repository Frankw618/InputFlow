import CoreData
import Foundation

extension SettingsBackupAppRule {
    init(_ rule: AppRule) {
        bundleId = rule.bundleId
        bundleName = rule.bundleName
        createdAt = rule.createdAt
        doNotRestoreKeyboard = rule.doNotRestoreKeyboard
        doRestoreKeyboard = rule.doRestoreKeyboard
        inputSourceId = rule.inputSourceId
        url = rule.url
    }

    func insert(in context: NSManagedObjectContext) {
        let rule = NSEntityDescription.insertNewObject(
            forEntityName: "AppRule",
            into: context
        ) as! AppRule
        rule.bundleId = bundleId
        rule.bundleName = bundleName
        rule.createdAt = createdAt
        rule.inputSourceId = inputSourceId
        rule.doNotRestoreKeyboard = doNotRestoreKeyboard
        rule.doRestoreKeyboard = doRestoreKeyboard
        rule.url = url
    }
}

extension SettingsBackupBrowserRule {
    init(_ rule: BrowserRule) {
        createdAt = rule.createdAt
        disabled = rule.disabled
        inputSourceId = rule.inputSourceId
        keyboardRestoreStrategyRaw = rule.keyboardRestoreStrategyRaw
        sample = rule.sample
        typeValue = rule.typeValue
        value = rule.value
    }

    func insert(in context: NSManagedObjectContext) {
        let rule = NSEntityDescription.insertNewObject(
            forEntityName: "BrowserRule",
            into: context
        ) as! BrowserRule
        rule.createdAt = createdAt
        rule.disabled = disabled
        rule.inputSourceId = inputSourceId
        rule.keyboardRestoreStrategyRaw = keyboardRestoreStrategyRaw
        rule.sample = sample
        rule.typeValue = typeValue ?? BrowserRuleType.domainSuffix.rawValue
        rule.value = value
    }
}

extension PreferencesVM {
    func importSettingsBackup(_ prepared: PreparedSettingsImport) throws {
        try prepared.replaceRules(in: container.viewContext)
        update { prepared.backup.preferences.apply(to: &$0) }
        clearKeyboardCache()
        notifyRuntimeRulesChanged()
    }

    func makeSettingsBackup(loginStatus: LoginItemModel.Status) throws -> SettingsBackup {
        guard !container.viewContext.hasChanges else { throw RuleValidationError.pendingChanges }
        let appRequest = AppRule.fetchRequest()
        appRequest.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "bundleId", ascending: true),
        ]
        let browserRequest = BrowserRule.fetchRequest()
        browserRequest.sortDescriptors = BrowserRule.sortDescriptors

        // A recovery file cannot promise to preserve registration when
        // Service Management cannot identify the installed app.
        guard loginStatus != .unavailable else { throw LoginItemModel.Failure.statusNotConfirmed }
        let exportedPreferences = SettingsBackupPreferences(preferences, launchAtLogin: loginStatus.isRequested)

        return SettingsBackup(
            app: .current,
            preferences: exportedPreferences,
            appRules: try container.viewContext.fetch(appRequest).map(SettingsBackupAppRule.init),
            browserRules: try container.viewContext.fetch(browserRequest).map(SettingsBackupBrowserRule.init)
        )
    }
}

extension PreparedSettingsImport {
    /// Only a snapshot proven to round-trip through the exporter
    /// can reach the save boundary. No file or JSON work runs in this block.
    @MainActor
    func replaceRules(in context: NSManagedObjectContext) throws {
        try RuleStore.performChanges(in: context) {
            for rule in try context.fetch(AppRule.fetchRequest()) { context.delete(rule) }
            for rule in try context.fetch(BrowserRule.fetchRequest()) { context.delete(rule) }
            backup.appRules.forEach { $0.insert(in: context) }
            backup.browserRules.forEach { $0.insert(in: context) }
        }
    }
}
