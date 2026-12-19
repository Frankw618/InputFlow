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
            return "The settings backup exceeds the 10 MiB limit.".i18n()
        }
    }
}

struct SettingsBackup: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1
    static let maximumFileSize = 10 * 1024 * 1024

    static func decode(from data: Data) throws -> SettingsBackup {
        guard data.count <= maximumFileSize else { throw SettingsBackupError.fileTooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(SettingsBackup.self, from: data)
        try backup.validate()
        return backup
    }

    func verifiedExport() throws -> SettingsExport {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        // A successful export must be accepted by the same format, rule and
        // size checks as an import, including recovery exports before replacement.
        return try SettingsExport(data: data)
    }

    fileprivate static func decodeCreatedAt<Key: CodingKey>(
        from container: KeyedDecodingContainer<Key>,
        legacyKey: Key,
        preciseKey: Key
    ) throws -> Date? {
        let legacy = try container.decodeIfPresent(Date.self, forKey: legacyKey)
        guard let precise = try container.decodeIfPresent(Double.self, forKey: preciseKey) else { return legacy }
        // Keep the traditional ISO8601 field for version-1 readers, adding
        // Date's exact reference-epoch interval for readers that understand it.
        // It must agree within the legacy field's one-second precision, not
        // silently override an unrelated date.
        guard precise.isFinite, let legacy,
              legacy.timeIntervalSinceReferenceDate.isFinite,
              abs(precise - legacy.timeIntervalSinceReferenceDate) < 1
        else {
            throw DecodingError.dataCorruptedError(
                forKey: preciseKey, in: container,
                debugDescription: "The precise creation time must be finite and agree with the ISO8601 creation time."
            )
        }
        return Date(timeIntervalSinceReferenceDate: precise)
    }

    let schemaVersion: Int
    let app: SettingsBackupApp
    let exportedAt: Date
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
        exportedAt = Date()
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
        app = try container.decodeIfPresent(SettingsBackupApp.self, forKey: .app) ?? .unknown
        exportedAt = try container.decodeIfPresent(Date.self, forKey: .exportedAt) ?? Date(timeIntervalSince1970: 0)
        preferences = try container.decode(SettingsBackupPreferences.self, forKey: .preferences)
        appRules = try container.decode([SettingsBackupAppRule].self, forKey: .appRules)
        browserRules = try container.decode([SettingsBackupBrowserRule].self, forKey: .browserRules)
        // Retired collections are intentionally not decoded. Their contents cannot
        // enable a removed service or prevent importing the remaining rules.
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(app, forKey: .app)
        try container.encode(exportedAt, forKey: .exportedAt)
        try container.encode(preferences, forKey: .preferences)
        try container.encode(appRules, forKey: .appRules)
        try container.encode(browserRules, forKey: .browserRules)
        // Upstream version 1 readers require these keys, even when unused.
        try container.encode([String](), forKey: .keyboardConfigs)
        try container.encode([String](), forKey: .hotKeyGroups)
        try container.encode([String: String](), forKey: .keyboardShortcuts)
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, app, exportedAt, preferences, appRules, browserRules
        case keyboardConfigs, hotKeyGroups, keyboardShortcuts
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

    static let unknown = Self(
        bundleIdentifier: nil,
        shortVersion: "unknown",
        buildVersion: 0
    )
}

struct SettingsBackupPreferences: Codable, Sendable, Equatable {
    var isLaunchAtLogin: Bool?
    var isEnhancedModeEnabled: Bool?
    var isRestorePreviouslyUsedInputSource: Bool?
    var systemWideDefaultKeyboardId: String?
    var browserAddressDefaultKeyboardId: String?
    var isEnableURLSwitchForSafari: Bool?
    var isEnableURLSwitchForSafariTechnologyPreview: Bool?
    var isEnableURLSwitchForChrome: Bool?
    var isEnableURLSwitchForChromium: Bool?
    var isEnableURLSwitchForArc: Bool?
    var isEnableURLSwitchForEdge: Bool?
    var isEnableURLSwitchForBrave: Bool?
    var isEnableURLSwitchForBraveBeta: Bool?
    var isEnableURLSwitchForBraveNightly: Bool?
    var isEnableURLSwitchForVivaldi: Bool?
    var isEnableURLSwitchForOpera: Bool?
    var isEnableURLSwitchForThorium: Bool?
    var isEnableURLSwitchForFirefox: Bool?
    var isEnableURLSwitchForFirefoxDeveloperEdition: Bool?
    var isEnableURLSwitchForFirefoxNightly: Bool?
    var isEnableURLSwitchForZen: Bool?
    var isEnableURLSwitchForDia: Bool?
    var isEnableURLSwitchForHelium: Bool?

    init() {}

    init(_ preferences: Preferences) {
        isLaunchAtLogin = preferences.isLaunchAtLogin
        isEnhancedModeEnabled = preferences.isEnhancedModeEnabled
        isRestorePreviouslyUsedInputSource = preferences.isRestorePreviouslyUsedInputSource
        systemWideDefaultKeyboardId = preferences.systemWideDefaultKeyboardId
        browserAddressDefaultKeyboardId = preferences.browserAddressDefaultKeyboardId
        for browser in Browser.allCases {
            self[keyPath: browser.profile.backup] = preferences[browser]
        }
    }

    func apply(to preferences: inout Preferences) {
        if let isLaunchAtLogin { preferences.isLaunchAtLogin = isLaunchAtLogin }
        if let isEnhancedModeEnabled { preferences.isEnhancedModeEnabled = isEnhancedModeEnabled }
        if let isRestorePreviouslyUsedInputSource {
            preferences.isRestorePreviouslyUsedInputSource = isRestorePreviouslyUsedInputSource
        }
        if let systemWideDefaultKeyboardId { preferences.systemWideDefaultKeyboardId = systemWideDefaultKeyboardId }
        if let browserAddressDefaultKeyboardId {
            preferences.browserAddressDefaultKeyboardId = browserAddressDefaultKeyboardId
        }
        for browser in Browser.allCases {
            if let enabled = self[keyPath: browser.profile.backup] { preferences[browser] = enabled }
        }
    }
}

struct SettingsBackupAppRule: Codable, Sendable, Equatable {
    let bundleId: String?
    let bundleName: String?
    let createdAt: Date?
    let doNotRestoreKeyboard: Bool?
    let doRestoreKeyboard: Bool?
    let inputSourceId: String?
    let removed: Bool?
    let url: URL?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        bundleId = try container.decodeIfPresent(String.self, forKey: .bundleId)
        bundleName = try container.decodeIfPresent(String.self, forKey: .bundleName)
        createdAt = try SettingsBackup.decodeCreatedAt(
            from: container, legacyKey: .createdAt, preciseKey: .createdAtTimeIntervalSinceReferenceDate
        )
        inputSourceId = try container.decodeIfPresent(String.self, forKey: .inputSourceId)
        removed = try container.decodeIfPresent(Bool.self, forKey: .removed)
        url = try container.decodeIfPresent(URL.self, forKey: .url)

        let decodedDoNotRestoreKeyboard = try container.decodeIfPresent(Bool.self, forKey: .doNotRestoreKeyboard)
        let decodedDoRestoreKeyboard = try container.decodeIfPresent(Bool.self, forKey: .doRestoreKeyboard)

        if decodedDoNotRestoreKeyboard == nil,
           decodedDoRestoreKeyboard == nil,
           let strategy = try container.decodeIfPresent(KeyboardRestoreStrategy.self, forKey: .keyboardRestoreStrategy)
        {
            doNotRestoreKeyboard = strategy == .UseDefaultKeyboardInstead
            doRestoreKeyboard = strategy == .RestorePreviouslyUsedOne
        } else {
            doNotRestoreKeyboard = decodedDoNotRestoreKeyboard
            doRestoreKeyboard = decodedDoRestoreKeyboard
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)

        try container.encodeIfPresent(bundleId, forKey: .bundleId)
        try container.encodeIfPresent(bundleName, forKey: .bundleName)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(createdAt?.timeIntervalSinceReferenceDate, forKey: .createdAtTimeIntervalSinceReferenceDate)
        try container.encode(doNotRestoreKeyboard ?? false, forKey: .doNotRestoreKeyboard)
        try container.encode(doRestoreKeyboard ?? false, forKey: .doRestoreKeyboard)
        try container.encodeIfPresent(inputSourceId, forKey: .inputSourceId)
        try container.encode(removed ?? false, forKey: .removed)
        try container.encodeIfPresent(url, forKey: .url)
    }

    private enum CodingKeys: String, CodingKey {
        case bundleId
        case bundleName
        case createdAt
        case createdAtTimeIntervalSinceReferenceDate
        case doNotRestoreKeyboard
        case doRestoreKeyboard
        case inputSourceId
        case keyboardRestoreStrategy
        case removed
        case url
    }
}

struct SettingsBackupBrowserRule: Codable, Sendable, Equatable {
    let createdAt: Date?
    let disabled: Bool?
    let inputSourceId: String?
    let keyboardRestoreStrategyRaw: String?
    let sample: String?
    let typeValue: Int32?
    let value: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        createdAt = try SettingsBackup.decodeCreatedAt(
            from: container, legacyKey: .createdAt, preciseKey: .createdAtTimeIntervalSinceReferenceDate
        )
        disabled = try container.decodeIfPresent(Bool.self, forKey: .disabled)
        inputSourceId = try container.decodeIfPresent(String.self, forKey: .inputSourceId)
        keyboardRestoreStrategyRaw = try container.decodeIfPresent(String.self, forKey: .keyboardRestoreStrategyRaw)
        sample = try container.decodeIfPresent(String.self, forKey: .sample)
        typeValue = try container.decodeIfPresent(Int32.self, forKey: .typeValue)
        value = try container.decodeIfPresent(String.self, forKey: .value)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(createdAt?.timeIntervalSinceReferenceDate, forKey: .createdAtTimeIntervalSinceReferenceDate)
        try container.encode(disabled ?? false, forKey: .disabled)
        try container.encodeIfPresent(inputSourceId, forKey: .inputSourceId)
        try container.encodeIfPresent(keyboardRestoreStrategyRaw, forKey: .keyboardRestoreStrategyRaw)
        try container.encodeIfPresent(sample, forKey: .sample)
        try container.encodeIfPresent(typeValue, forKey: .typeValue)
        try container.encodeIfPresent(value, forKey: .value)
    }

    private enum CodingKeys: String, CodingKey {
        case createdAt, createdAtTimeIntervalSinceReferenceDate, disabled, inputSourceId
        case keyboardRestoreStrategyRaw, sample, typeValue, value
    }
}
