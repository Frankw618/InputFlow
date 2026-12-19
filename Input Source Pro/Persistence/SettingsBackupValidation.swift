import Foundation

extension SettingsBackup {
    func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw SettingsBackupError.unsupportedSchemaVersion(schemaVersion)
        }
        try Self.validateRules(appRules: appRules, browserRules: browserRules)
    }

    static func validateRules(appRules: [SettingsBackupAppRule], browserRules: [SettingsBackupBrowserRule]) throws {
        var appIdentifiers = Set<String>()
        for rule in appRules {
            guard let identifier = rule.bundleId,
                  !identifier.isEmpty,
                  identifier == identifier.trimmingCharacters(in: .whitespacesAndNewlines),
                  let name = rule.bundleName, !name.isEmpty,
                  rule.createdAt != nil, rule.url?.isFileURL == true
            else { throw RuleValidationError.invalidApplicationRule }
            guard appIdentifiers.insert(identifier).inserted else {
                throw RuleValidationError.duplicateApplicationRule
            }
        }
        var browserMatches = Set<String>()
        for rule in browserRules {
            guard let rawType = rule.typeValue, let type = BrowserRuleType(rawValue: rawType) else {
                throw RuleValidationError.invalidRuleType
            }
            let value = try BrowserRule.validatedValue(type: type, value: rule.value)
            guard browserMatches.insert("\(rawType):\(value)").inserted else {
                throw RuleValidationError.duplicateBrowserRule
            }
            if let strategy = rule.keyboardRestoreStrategyRaw, !strategy.isEmpty,
               KeyboardRestoreStrategy(rawValue: strategy) == nil {
                throw RuleValidationError.invalidRestoreStrategy
            }
        }
    }
}

/// An immutable, size-checked export. Reuse validation across file write and
/// byte-for-byte verification, without reparsing identical data on the UI thread.
struct SettingsExport: Sendable {
    let data: Data
    let preferences: SettingsBackupPreferences

    init(data: Data) throws {
        preferences = try SettingsBackup.decode(from: data).preferences
        self.data = data
    }
}

struct PreparedSettingsImport: Sendable {
    let backup: SettingsBackup

    init(_ backup: SettingsBackup, over current: SettingsBackupPreferences) throws {
        // Sparse V1 fields inherit current preferences. The projection is never
        // applied to UserDefaults, even temporarily. A login failure can leave
        // either boolean value, so reserve the longer representation.
        var projected = backup.preferences
        projected.isLaunchAtLogin = false
        if projected.isEnhancedModeEnabled == nil { projected.isEnhancedModeEnabled = current.isEnhancedModeEnabled }
        if projected.isRestorePreviouslyUsedInputSource == nil {
            projected.isRestorePreviouslyUsedInputSource = current.isRestorePreviouslyUsedInputSource
        }
        if projected.systemWideDefaultKeyboardId == nil {
            projected.systemWideDefaultKeyboardId = current.systemWideDefaultKeyboardId
        }
        if projected.browserAddressDefaultKeyboardId == nil {
            projected.browserAddressDefaultKeyboardId = current.browserAddressDefaultKeyboardId
        }
        for browser in Browser.allCases {
            let key = browser.profile.backup
            if projected[keyPath: key] == nil { projected[keyPath: key] = current[keyPath: key] }
        }
        let full = SettingsBackup(app: .current, preferences: projected, appRules: backup.appRules,
                                  browserRules: backup.browserRules)
        _ = try full.verifiedExport()
        self.backup = backup
    }
}
