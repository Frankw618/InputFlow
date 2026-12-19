import Foundation

extension SettingsBackup {
    func validate() throws {
        if let browsers = preferences.enabledBrowsers,
           browsers.count > Browser.allCases.count || Set(browsers).count != browsers.count {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Duplicate browser identifier"))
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
                  rule.createdAt?.timeIntervalSinceReferenceDate.isFinite == true, rule.url?.isFileURL == true
            else { throw RuleValidationError.invalidApplicationRule }
            guard appIdentifiers.insert(identifier).inserted else {
                throw RuleValidationError.duplicateApplicationRule
            }
        }
        var browserMatches = Set<String>()
        for rule in browserRules {
            if let created = rule.createdAt, !created.timeIntervalSinceReferenceDate.isFinite {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid browser rule date"))
            }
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

extension SettingsBackupPreferences {
    /// A failed login change can leave either system state. JSON "false"
    /// occupies one more byte than "true", even in the compact representation.
    var exportCapacity: Int {
        SettingsBackup.maximumFileSize - (isLaunchAtLogin == true ? 1 : 0)
    }
}

/// An immutable, size-checked export. Reuse validation across file write and
/// byte-for-byte verification, without reparsing identical data on the UI thread.
struct SettingsExport: Sendable {
    let data: Data
    let preferences: SettingsBackupPreferences

    init(data: Data) throws {
        preferences = try SettingsBackup.decode(from: data).preferences
        guard data.count <= preferences.exportCapacity else { throw SettingsBackupError.fileTooLarge }
        self.data = data
    }
}

struct PreparedSettingsImport: Sendable {
    let backup: SettingsBackup

    init(_ backup: SettingsBackup, over current: SettingsBackupPreferences) throws {
        // Omitted fields inherit current preferences. The projection is never
        // applied to UserDefaults, even temporarily. The exporter reserves
        // space for either outcome without changing the requested login value.
        var projected = backup.preferences
        projected.isLaunchAtLogin = projected.isLaunchAtLogin ?? current.isLaunchAtLogin ?? false
        if projected.isRestorePreviouslyUsedInputSource == nil {
            projected.isRestorePreviouslyUsedInputSource = current.isRestorePreviouslyUsedInputSource
        }
        if projected.systemWideDefaultKeyboardId == nil {
            projected.systemWideDefaultKeyboardId = current.systemWideDefaultKeyboardId
        }
        if projected.browserAddressDefaultKeyboardId == nil {
            projected.browserAddressDefaultKeyboardId = current.browserAddressDefaultKeyboardId
        }
        projected.enabledBrowsers = projected.enabledBrowsers ?? current.enabledBrowsers
        let full = SettingsBackup(app: .current, preferences: projected, appRules: backup.appRules,
                                  browserRules: backup.browserRules)
        _ = try full.verifiedExport()
        self.backup = backup
    }
}
