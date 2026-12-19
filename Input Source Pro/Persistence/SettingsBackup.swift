import Foundation

enum SettingsBackupError: LocalizedError {
    case unsupportedSchemaVersion(Int)
    case saveFailed
    case invalidFile
    case fileTooLarge

    var errorDescription: String? {
        switch self {
        case let .unsupportedSchemaVersion(version):
            return String(format: "Unsupported settings backup version %@".i18n(), "\(version)")
        case .saveFailed:
            return "Unable to save imported settings.".i18n()
        case .invalidFile:
            return "The settings backup must be a regular file.".i18n()
        case .fileTooLarge:
            return "Settings Backup Size Limit".i18n()
        }
    }
}

struct SettingsBackup: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 2
    static let maximumFileSize = 10 * 1024 * 1024

    static func decode(from data: Data) throws -> SettingsBackup {
        guard data.count <= maximumFileSize else { throw SettingsBackupError.fileTooLarge }
        let decoder = JSONDecoder()
        return try decoder.decode(SettingsBackup.self, from: data)
    }

    func verifiedExport() throws -> SettingsExport {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        if data.count > preferences.exportCapacity {
            // Keep files at the pretty-print boundary restorable.
            // Only whitespace is optional. Never truncate a rule or sample.
            encoder.outputFormatting.remove(.prettyPrinted)
            data = try encoder.encode(self)
        }
        return try SettingsExport(data: data)
    }

    let schemaVersion: Int
    let app: SettingsBackupApp
    let exportedAt: String
    let preferences: SettingsBackupPreferences
    let appRules: [SettingsBackupAppRule]
    let browserRules: [SettingsBackupBrowserRule]

    init(
        app: SettingsBackupApp,
        preferences: SettingsBackupPreferences,
        appRules: [SettingsBackupAppRule],
        browserRules: [SettingsBackupBrowserRule]
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.app = app
        // Fixed-width UTC metadata. Rule dates use Codable's exact reference
        // interval, keeping the ordering of changes within the same second.
        exportedAt = Date().ISO8601Format()
        self.preferences = preferences
        self.appRules = appRules
        self.browserRules = browserRules
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else {
            throw SettingsBackupError.unsupportedSchemaVersion(schemaVersion)
        }
        app = try container.decode(SettingsBackupApp.self, forKey: .app)
        exportedAt = try container.decode(String.self, forKey: .exportedAt)
        _ = try Date(exportedAt, strategy: .iso8601)
        preferences = try container.decode(SettingsBackupPreferences.self, forKey: .preferences)
        appRules = try container.decode([SettingsBackupAppRule].self, forKey: .appRules)
        browserRules = try container.decode([SettingsBackupBrowserRule].self, forKey: .browserRules)
        try validate()
    }
}

struct SettingsBackupApp: Codable, Sendable, Equatable {
    let bundleIdentifier: String?
    let shortVersion: String
    let buildVersion: Int

    static var current: Self {
        Self(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            shortVersion: Bundle.main.shortVersion,
            buildVersion: Bundle.main.buildVersion
        )
    }
}

struct SettingsBackupPreferences: Codable, Sendable, Equatable {
    var isLaunchAtLogin: Bool?
    var isRestorePreviouslyUsedInputSource: Bool?
    var systemWideDefaultKeyboardId: String?
    var browserAddressDefaultKeyboardId: String?
    var enabledBrowsers: [Browser]?

    init() {}

    init(_ preferences: Preferences, launchAtLogin: Bool) {
        isLaunchAtLogin = launchAtLogin
        isRestorePreviouslyUsedInputSource = preferences.isRestorePreviouslyUsedInputSource
        systemWideDefaultKeyboardId = preferences.systemWideDefaultKeyboardId
        browserAddressDefaultKeyboardId = preferences.browserAddressDefaultKeyboardId
        enabledBrowsers = Browser.allCases.filter { preferences[$0] }
    }

    func apply(to preferences: inout Preferences) {
        // Login registration has a separate, fallible post-commit step.
        if let isRestorePreviouslyUsedInputSource {
            preferences.isRestorePreviouslyUsedInputSource = isRestorePreviouslyUsedInputSource
        }
        if let systemWideDefaultKeyboardId { preferences.systemWideDefaultKeyboardId = systemWideDefaultKeyboardId }
        if let browserAddressDefaultKeyboardId {
            preferences.browserAddressDefaultKeyboardId = browserAddressDefaultKeyboardId
        }
        if let enabledBrowsers {
            for browser in Browser.allCases { preferences[browser] = enabledBrowsers.contains(browser) }
        }
    }
}

struct SettingsBackupAppRule: Codable, Sendable, Equatable {
    let bundleId: String?
    let bundleName: String?
    let createdAt: Date?
    let doNotRestoreKeyboard: Bool
    let doRestoreKeyboard: Bool
    let inputSourceId: String?
    let url: URL?
}

struct SettingsBackupBrowserRule: Codable, Sendable, Equatable {
    let createdAt: Date?
    let disabled: Bool
    let inputSourceId: String?
    let keyboardRestoreStrategyRaw: String?
    let sample: String?
    let typeValue: Int32?
    let value: String?
}
