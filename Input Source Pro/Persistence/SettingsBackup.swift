import CoreData
import Darwin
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

struct SettingsBackup: Codable {
    static let currentSchemaVersion = 1
    static let maximumFileSize = 10 * 1024 * 1024

    static func readData(from url: URL) throws -> Data {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw SettingsBackupError.invalidFile }
        // A URL request can point to a FIFO or device. Open without waiting for
        // a writer, then validate the actual descriptor before reading bytes.
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { throw SettingsBackupError.invalidFile }
        guard metadata.st_size <= maximumFileSize else { throw SettingsBackupError.fileTooLarge }

        // Bound each read too: a file can grow after fstat. No rules are
        // replaced until this complete, bounded snapshot has been decoded.
        var data = Data()
        while let chunk = try handle.read(upToCount: min(65_536, maximumFileSize - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= maximumFileSize - data.count else { throw SettingsBackupError.fileTooLarge }
            data.append(chunk)
        }
        return data
    }

    static func decode(from data: Data) throws -> SettingsBackup {
        guard data.count <= maximumFileSize else { throw SettingsBackupError.fileTooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(SettingsBackup.self, from: data)
        try backup.validate()
        return backup
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        // A successful export must be accepted by the same format, rule and
        // size checks as an import, including recovery exports before replacement.
        _ = try Self.decode(from: data)
        return data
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

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, app, exportedAt, preferences, appRules, browserRules
        case keyboardConfigs, hotKeyGroups, keyboardShortcuts
    }
}

struct SettingsBackupApp: Codable {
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

struct SettingsBackupPreferences: Codable {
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
        isEnableURLSwitchForSafari = preferences.isEnableURLSwitchForSafari
        isEnableURLSwitchForSafariTechnologyPreview = preferences.isEnableURLSwitchForSafariTechnologyPreview
        isEnableURLSwitchForChrome = preferences.isEnableURLSwitchForChrome
        isEnableURLSwitchForChromium = preferences.isEnableURLSwitchForChromium
        isEnableURLSwitchForArc = preferences.isEnableURLSwitchForArc
        isEnableURLSwitchForEdge = preferences.isEnableURLSwitchForEdge
        isEnableURLSwitchForBrave = preferences.isEnableURLSwitchForBrave
        isEnableURLSwitchForBraveBeta = preferences.isEnableURLSwitchForBraveBeta
        isEnableURLSwitchForBraveNightly = preferences.isEnableURLSwitchForBraveNightly
        isEnableURLSwitchForVivaldi = preferences.isEnableURLSwitchForVivaldi
        isEnableURLSwitchForOpera = preferences.isEnableURLSwitchForOpera
        isEnableURLSwitchForThorium = preferences.isEnableURLSwitchForThorium
        isEnableURLSwitchForFirefox = preferences.isEnableURLSwitchForFirefox
        isEnableURLSwitchForFirefoxDeveloperEdition = preferences.isEnableURLSwitchForFirefoxDeveloperEdition
        isEnableURLSwitchForFirefoxNightly = preferences.isEnableURLSwitchForFirefoxNightly
        isEnableURLSwitchForZen = preferences.isEnableURLSwitchForZen
        isEnableURLSwitchForDia = preferences.isEnableURLSwitchForDia
        isEnableURLSwitchForHelium = preferences.isEnableURLSwitchForHelium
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
        if let isEnableURLSwitchForSafari { preferences.isEnableURLSwitchForSafari = isEnableURLSwitchForSafari }
        if let isEnableURLSwitchForSafariTechnologyPreview {
            preferences.isEnableURLSwitchForSafariTechnologyPreview = isEnableURLSwitchForSafariTechnologyPreview
        }
        if let isEnableURLSwitchForChrome { preferences.isEnableURLSwitchForChrome = isEnableURLSwitchForChrome }
        if let isEnableURLSwitchForChromium { preferences.isEnableURLSwitchForChromium = isEnableURLSwitchForChromium }
        if let isEnableURLSwitchForArc { preferences.isEnableURLSwitchForArc = isEnableURLSwitchForArc }
        if let isEnableURLSwitchForEdge { preferences.isEnableURLSwitchForEdge = isEnableURLSwitchForEdge }
        if let isEnableURLSwitchForBrave { preferences.isEnableURLSwitchForBrave = isEnableURLSwitchForBrave }
        if let isEnableURLSwitchForBraveBeta { preferences.isEnableURLSwitchForBraveBeta = isEnableURLSwitchForBraveBeta }
        if let isEnableURLSwitchForBraveNightly {
            preferences.isEnableURLSwitchForBraveNightly = isEnableURLSwitchForBraveNightly
        }
        if let isEnableURLSwitchForVivaldi { preferences.isEnableURLSwitchForVivaldi = isEnableURLSwitchForVivaldi }
        if let isEnableURLSwitchForOpera { preferences.isEnableURLSwitchForOpera = isEnableURLSwitchForOpera }
        if let isEnableURLSwitchForThorium { preferences.isEnableURLSwitchForThorium = isEnableURLSwitchForThorium }
        if let isEnableURLSwitchForFirefox { preferences.isEnableURLSwitchForFirefox = isEnableURLSwitchForFirefox }
        if let isEnableURLSwitchForFirefoxDeveloperEdition {
            preferences.isEnableURLSwitchForFirefoxDeveloperEdition = isEnableURLSwitchForFirefoxDeveloperEdition
        }
        if let isEnableURLSwitchForFirefoxNightly {
            preferences.isEnableURLSwitchForFirefoxNightly = isEnableURLSwitchForFirefoxNightly
        }
        if let isEnableURLSwitchForZen { preferences.isEnableURLSwitchForZen = isEnableURLSwitchForZen }
        if let isEnableURLSwitchForDia { preferences.isEnableURLSwitchForDia = isEnableURLSwitchForDia }
        if let isEnableURLSwitchForHelium { preferences.isEnableURLSwitchForHelium = isEnableURLSwitchForHelium }
    }
}

struct SettingsBackupAppRule: Codable {
    let bundleId: String?
    let bundleName: String?
    let createdAt: Date?
    let doNotRestoreKeyboard: Bool?
    let doRestoreKeyboard: Bool?
    let inputSourceId: String?
    let removed: Bool?
    let url: URL?

    init(_ rule: AppRule) {
        bundleId = rule.bundleId
        bundleName = rule.bundleName
        createdAt = rule.createdAt
        doNotRestoreKeyboard = rule.doNotRestoreKeyboard
        doRestoreKeyboard = rule.doRestoreKeyboard
        inputSourceId = rule.inputSourceId
        removed = rule.removed
        url = rule.url
    }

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
        try container.encodeIfPresent(doNotRestoreKeyboard, forKey: .doNotRestoreKeyboard)
        try container.encodeIfPresent(doRestoreKeyboard, forKey: .doRestoreKeyboard)
        try container.encodeIfPresent(inputSourceId, forKey: .inputSourceId)
        try container.encodeIfPresent(removed, forKey: .removed)
        try container.encodeIfPresent(url, forKey: .url)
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
        rule.doNotRestoreKeyboard = doNotRestoreKeyboard ?? false
        rule.doRestoreKeyboard = doRestoreKeyboard ?? false
        rule.removed = removed ?? false
        rule.url = url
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

struct SettingsBackupBrowserRule: Codable {
    let createdAt: Date?
    let disabled: Bool?
    let inputSourceId: String?
    let keyboardRestoreStrategyRaw: String?
    let sample: String?
    let typeValue: Int32?
    let value: String?

    init(_ rule: BrowserRule) {
        createdAt = rule.createdAt
        disabled = rule.disabled
        inputSourceId = rule.inputSourceId
        keyboardRestoreStrategyRaw = rule.keyboardRestoreStrategyRaw
        sample = rule.sample
        typeValue = rule.typeValue
        value = rule.value
    }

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
        try container.encodeIfPresent(disabled, forKey: .disabled)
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

    func insert(in context: NSManagedObjectContext) {
        let rule = NSEntityDescription.insertNewObject(
            forEntityName: "BrowserRule",
            into: context
        ) as! BrowserRule
        rule.createdAt = createdAt
        rule.disabled = disabled ?? false
        rule.inputSourceId = inputSourceId
        rule.keyboardRestoreStrategyRaw = keyboardRestoreStrategyRaw
        rule.sample = sample
        rule.typeValue = typeValue ?? BrowserRuleType.domainSuffix.rawValue
        rule.value = value
    }
}

extension PreferencesVM {
    func exportSettingsBackupData() throws -> Data {
        try makeSettingsBackup().encodedData()
    }

    func readSettingsBackup(from url: URL) throws -> SettingsBackup {
        try Self.decodeSettingsBackup(from: SettingsBackup.readData(from: url))
    }

    static func decodeSettingsBackup(from data: Data) throws -> SettingsBackup {
        try SettingsBackup.decode(from: data)
    }

    func importSettingsBackup(_ backup: SettingsBackup) throws {
        try backup.replaceRules(in: container.viewContext)
        update { backup.preferences.apply(to: &$0) }
        clearKeyboardCache()
        notifyRuntimeRulesChanged()
    }
}

private extension PreferencesVM {
    func makeSettingsBackup() throws -> SettingsBackup {
        let appRequest = AppRule.fetchRequest()
        appRequest.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "bundleId", ascending: true),
        ]
        let browserRequest = BrowserRule.fetchRequest()
        browserRequest.sortDescriptors = BrowserRule.sortDescriptors

        var exportedPreferences = SettingsBackupPreferences(preferences)
        exportedPreferences.isLaunchAtLogin = LoginItemModel.systemStatus().isRequested

        return SettingsBackup(
            app: .current,
            preferences: exportedPreferences,
            appRules: try container.viewContext.fetch(appRequest).map(SettingsBackupAppRule.init),
            browserRules: try container.viewContext.fetch(browserRequest).map(SettingsBackupBrowserRule.init)
        )
    }
}

extension SettingsBackup {
    /// Replace only active rule entities. Retired records stay untouched so the
    /// existing store remains compatible without a destructive migration.
    @MainActor
    func replaceRules(in context: NSManagedObjectContext) throws {
        try validate()
        try RuleStore.performChanges(in: context) {
            for rule in try context.fetch(AppRule.fetchRequest()) { context.delete(rule) }
            for rule in try context.fetch(BrowserRule.fetchRequest()) { context.delete(rule) }
            appRules.forEach { $0.insert(in: context) }
            browserRules.forEach { $0.insert(in: context) }
        }
    }
}
