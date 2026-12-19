import AppKit
import Combine

/// One import path for Settings and URL requests. Confirmation and a durable
/// recovery backup always precede replacement, including legacy silent URLs.
@MainActor
final class SettingsImportCoordinator: ObservableObject {
    enum Outcome: Equatable {
        case cancelled
        case imported(backupURL: URL, requiresLoginApproval: Bool)
    }

    enum Failure: LocalizedError {
        case loginSettingFailed(backupURL: URL, detail: String)

        var errorDescription: String? {
            switch self {
            case let .loginSettingFailed(backupURL, detail):
                return String(format: "Import Settings Partial Login Failure".i18n(), backupURL.path, detail)
            }
        }
    }

    @Published private(set) var isBusy = false
    private var pendingURLs = PendingURLRequests()
    private var isPresentingQueueWarning = false
    private let readBackup: (URL) throws -> SettingsBackup
    private let exportCurrentSettings: () throws -> Data
    private let applyBackup: (SettingsBackup) throws -> Void
    private let updateLoginSetting: (Bool) throws -> Bool
    private let confirm: (SettingsBackup) -> Bool
    private let present: (String, String, NSAlert.Style) -> Void
    private let backupDirectory: URL
    private let now: () -> Date

    convenience init(preferencesVM: PreferencesVM, loginItemModel: LoginItemModel) {
        self.init(
            backupDirectory: InputFlowStorage.directoryURL.appendingPathComponent("Backups", isDirectory: true),
            readBackup: preferencesVM.readSettingsBackup,
            exportCurrentSettings: preferencesVM.exportSettingsBackupData,
            applyBackup: preferencesVM.importSettingsBackup,
            updateLoginSetting: { enabled in
                defer {
                    preferencesVM.update { $0.isLaunchAtLogin = loginItemModel.isRequested }
                }
                return try loginItemModel.setEnabled(enabled) == .requiresApproval
            },
            confirm: Self.confirmReplacement,
            present: Self.presentResult
        )
    }

    init(
        backupDirectory: URL,
        readBackup: @escaping (URL) throws -> SettingsBackup,
        exportCurrentSettings: @escaping () throws -> Data,
        applyBackup: @escaping (SettingsBackup) throws -> Void,
        updateLoginSetting: @escaping (Bool) throws -> Bool,
        confirm: @escaping (SettingsBackup) -> Bool,
        present: @escaping (String, String, NSAlert.Style) -> Void,
        now: @escaping () -> Date = Date.init
    ) {
        self.backupDirectory = backupDirectory
        self.readBackup = readBackup
        self.exportCurrentSettings = exportCurrentSettings
        self.applyBackup = applyBackup
        self.updateLoginSetting = updateLoginSetting
        self.confirm = confirm
        self.present = present
        self.now = now
    }

    func requestImport(from url: URL) {
        // Do not let the overload notice itself become another admission loop.
        guard !isPresentingQueueWarning else { return }
        pendingURLs.append(url)
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        // Each admitted request gets its own confirmation, with finite work
        // even when every nested dialog receives another external request.
        var processed = 0
        while processed < PendingURLRequests.maximumPerDrain,
              let nextURL = pendingURLs.popFirst() {
            processed += 1
            do {
                switch try performImport(from: nextURL) {
                case .cancelled:
                    break
                case let .imported(_, requiresLoginApproval):
                    present(
                        "Settings Imported".i18n(),
                        (requiresLoginApproval
                         ? "Import Settings Login Approval Required"
                         : "Settings Imported Message").i18n(),
                        .informational
                    )
                }
            } catch {
                present("Import Settings Failed".i18n(), error.localizedDescription, .critical)
            }
        }
        if pendingURLs.finishDrain() {
            isPresentingQueueWarning = true
            defer { isPresentingQueueWarning = false }
            present("Import Request Limit Reached".i18n(), "Import Request Limit Message".i18n(), .warning)
        }
    }

    func performImport(from url: URL) throws -> Outcome {
        let backup = try readBackup(url)
        try backup.validate()
        guard confirm(backup) else { return .cancelled }

        let recoveryURL = try writeRecoveryBackup()
        try applyBackup(backup)

        var requiresLoginApproval = false
        if let enabled = backup.preferences.isLaunchAtLogin {
            do {
                requiresLoginApproval = try updateLoginSetting(enabled)
            } catch {
                // Rules have already committed. Report that partial outcome and
                // the verified recovery file instead of claiming a rollback.
                throw Failure.loginSettingFailed(backupURL: recoveryURL, detail: error.localizedDescription)
            }
        }
        return .imported(backupURL: recoveryURL, requiresLoginApproval: requiresLoginApproval)
    }

    private func writeRecoveryBackup() throws -> URL {
        let data = try exportCurrentSettings()
        // Refuse a snapshot that could not restore the current state. Byte
        // equality alone does not prove that its format, rules or size are valid.
        _ = try SettingsBackup.decode(from: data)
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmssSSS"
        let name = "settings-backup-\(formatter.string(from: now()))-\(UUID().uuidString.lowercased()).json"
        let url = backupDirectory.appendingPathComponent(name)
        try Self.writeVerifiedRecoveryBackup(data, to: url)
        pruneRecoveryBackups(preserving: url)
        return url
    }

    static func writeVerifiedRecoveryBackup(
        _ data: Data,
        to url: URL,
        read: (URL) throws -> Data = SettingsBackup.readData
    ) throws {
        // This path is a newly allocated UUID, never an existing recovery file.
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
        do {
            try data.write(to: url, options: .atomic)
            let storedData = try read(url)
            guard storedData == data else { throw CocoaError(.fileWriteUnknown) }
            _ = try SettingsBackup.decode(from: storedData)
        } catch {
            // Failed readback must not accumulate one unverified file per retry.
            // Keep every older verified backup and preserve the original error.
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func pruneRecoveryBackups(preserving currentURL: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: backupDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let older = files.filter {
            $0 != currentURL && $0.lastPathComponent.hasPrefix("settings-backup-") && $0.pathExtension == "json"
        }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        for file in older.dropFirst(9) { try? FileManager.default.removeItem(at: file) }
    }

    private static func confirmReplacement(_ backup: SettingsBackup) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace Current Settings?".i18n()
        alert.informativeText = "Import Settings Confirmation Message".i18n()
        if backup.preferences.isLaunchAtLogin != nil {
            alert.informativeText += "\n\n" + "Import Settings Includes Login Setting".i18n()
        }
        alert.addButton(withTitle: "Import Settings".i18n())
        alert.addButton(withTitle: "Cancel".i18n())
        return alert.runModal() == .alertFirstButtonReturn
    }

    private static func presentResult(_ title: String, _ message: String, _ style: NSAlert.Style) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
