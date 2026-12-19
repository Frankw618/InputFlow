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
    struct Revision: Equatable {
        let rules: Int
        let preferences: SettingsBackupPreferences
    }

    private let io: SettingsBackupIO
    private let revision: () -> Revision
    private let readBackup: (URL) async throws -> SettingsBackup
    private let exportCurrentSettings: () async throws -> SettingsExport
    private let applyBackup: (PreparedSettingsImport) throws -> Void
    private(set) var operation: Task<Void, Never>?
    private let updateLoginSetting: (Bool) throws -> Bool
    private let confirm: (SettingsBackup) -> Bool
    private let present: (String, String, NSAlert.Style) -> Void
    private let backupDirectory: URL
    private let now: () -> Date

    convenience init(preferencesVM: PreferencesVM, loginItemModel: LoginItemModel) {
        let io = SettingsBackupIO()
        self.init(
            io: io,
            revision: {
                var preferences = SettingsBackupPreferences(preferencesVM.preferences)
                preferences.isLaunchAtLogin = LoginItemModel.systemStatus().isRequested
                return Revision(rules: preferencesVM.runtimeRuleChangeNotifier.version, preferences: preferences)
            },
            backupDirectory: InputFlowStorage.directoryURL.appendingPathComponent("Backups", isDirectory: true),
            readBackup: { try await io.read($0) },
            exportCurrentSettings: {
                let snapshot = try preferencesVM.makeSettingsBackup()
                return try await io.export(snapshot)
            },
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
        io: SettingsBackupIO = SettingsBackupIO(),
        revision: @escaping () -> Revision = { Revision(rules: 0, preferences: .init()) },
        backupDirectory: URL,
        readBackup: @escaping (URL) async throws -> SettingsBackup,
        exportCurrentSettings: @escaping () async throws -> SettingsExport,
        applyBackup: @escaping (PreparedSettingsImport) throws -> Void,
        updateLoginSetting: @escaping (Bool) throws -> Bool,
        confirm: @escaping (SettingsBackup) -> Bool,
        present: @escaping (String, String, NSAlert.Style) -> Void,
        now: @escaping () -> Date = Date.init
    ) {
        self.io = io
        self.revision = revision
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
        startIfIdle()
    }

    func requestExport(to url: URL) {
        startIfIdle(export: url)
    }

    private func startIfIdle(export: URL? = nil) {
        guard !isBusy else { return }
        isBusy = true
        operation = Task { [self] in
            defer { operation = nil; isBusy = false }
            if let export {
                do {
                    let snapshot = try await exportCurrentSettings()
                    try await io.write(snapshot, to: export)
                    present("Settings Exported".i18n(), "Settings Exported Message".i18n(), .informational)
                } catch {
                    present("Export Settings Failed".i18n(), error.localizedDescription, .critical)
                }
            }
            await drain()
        }
    }

    private func drain() async {
        // Each admitted request gets its own confirmation, with finite work
        // even when every nested dialog receives another external request.
        var processed = 0
        while processed < PendingURLRequests.maximumPerDrain,
              let nextURL = pendingURLs.popFirst() {
            processed += 1
            do {
                switch try await performImport(from: nextURL) {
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

    func performImport(from url: URL) async throws -> Outcome {
        let original = revision()
        let backup = try await readBackup(url)
        guard revision() == original else { throw RuleValidationError.pendingChanges }
        guard confirm(backup) else { return .cancelled }
        guard revision() == original else { throw RuleValidationError.pendingChanges }
        let current = try await exportCurrentSettings()
        let (prepared, recoveryURL) = try await io.prepare(
            backup, replacing: current, in: backupDirectory, now: now()
        )
        guard revision() == original else { throw RuleValidationError.pendingChanges }
        try Task.checkCancellation()
        try applyBackup(prepared)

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
