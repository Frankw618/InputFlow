import Cocoa
import LaunchAtLogin

class AppDelegate: NSObject, NSApplicationDelegate {
    var navigationVM: NavigationVM!
    var inputSourceCoordinator: InputSourceCoordinator!
    var preferencesVM: PreferencesVM!
    var permissionsVM: PermissionsVM!
    var applicationVM: ApplicationVM!
    var inputSourceVM: InputSourceVM!
    var statusItemController: StatusItemController!

    private let isTestHost: Bool

    private var shouldRunApplication: Bool {
        !isTestHost && !Self.isRunningTests
    }

    static var isRunningTests: Bool {
        isTestEnvironment(
            environment: ProcessInfo.processInfo.environment,
            hasXCTestRuntime: NSClassFromString("XCTestCase") != nil
        )
    }

    static func isTestEnvironment(environment: [String: String], hasXCTestRuntime: Bool) -> Bool {
        hasXCTestRuntime || [
            "XCTestConfigurationFilePath",
            "XCTestBundlePath",
            "XCTestSessionIdentifier",
        ].contains { environment[$0] != nil }
    }

    init(isTestHost: Bool = AppDelegate.isRunningTests) {
        self.isTestHost = isTestHost
        super.init()
    }

    /// `false` until the view models are ready in `applicationDidFinishLaunching`.
    /// URLs that arrive before then are queued in `pendingURLs` and drained once.
    private var isReadyForURLs = false
    private var pendingURLs: [URL] = []

    /// Timestamp of the most recent `inputflow://` action. An activation that
    /// lands within `urlActivationSuppressionWindow` of it is the foregrounding
    /// `open` triggers, so it must not also pop Preferences. A timestamp (vs. a
    /// one-shot flag) auto-expires — it can't linger and swallow a later genuine
    /// activation — and it absorbs every activation in the same `open` burst.
    private var lastURLActionAt: Date?

    /// How recently a URL action must have happened for an activation to be
    /// attributed to it.
    static let urlActivationSuppressionWindow: TimeInterval = 2

    /// `open <url>` activates the app a beat *before* it delivers the URL, so the
    /// activation handler waits this long before deciding whether to open
    /// Preferences — giving an incoming URL action time to arrive and cancel it.
    static let urlActivationGrace: TimeInterval = 0.35

    /// Whether an activation observed at `now` should be attributed to a URL
    /// action at `lastURLActionAt` (and so skip opening Preferences). Pure, so the
    /// window logic can be unit-tested without driving the AppKit lifecycle.
    static func shouldSuppressPreferences(
        lastURLActionAt: Date?,
        now: Date,
        window: TimeInterval = urlActivationSuppressionWindow
    ) -> Bool {
        guard let last = lastURLActionAt else { return false }
        let elapsed = now.timeIntervalSince(last)
        return elapsed >= 0 && elapsed < window
    }

    func applicationDidFinishLaunching(_: Notification) {
        // Hosted tests must not open the user's store, switch input sources,
        // register login items, or display production windows.
        guard shouldRunApplication else { return }
        navigationVM = NavigationVM()
        permissionsVM = PermissionsVM()
        preferencesVM = PreferencesVM(permissionsVM: permissionsVM)
        if let error = preferencesVM.startupError {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            presentResultAlert(
                title: "Unable to Open Rules".i18n(),
                message: "InputFlow could not open or migrate your rules. Existing Input Source Pro data has not been changed.".i18n() + "\n\n" + error.localizedDescription,
                style: .critical
            )
            NSApp.terminate(nil)
            return
        }
        applicationVM = ApplicationVM(preferencesVM: preferencesVM)
        inputSourceVM = InputSourceVM(preferencesVM: preferencesVM)
        inputSourceCoordinator = InputSourceCoordinator(
            preferencesVM: preferencesVM,
            applicationVM: applicationVM,
            inputSourceVM: inputSourceVM
        )

        statusItemController = StatusItemController(
            navigationVM: navigationVM,
            permissionsVM: permissionsVM,
            preferencesVM: preferencesVM,
            applicationVM: applicationVM,
            inputSourceVM: inputSourceVM
        )
        
        LaunchAtLogin.migrateIfNeeded()
        openPreferencesAtFirstLaunch()
        updateInstallVersionInfo()

        isReadyForURLs = true
        let queuedURLs = pendingURLs
        pendingURLs.removeAll()
        queuedURLs.forEach(handleIncomingURL)
    }

    func applicationDidBecomeActive(_: Notification) {
        requestPreferencesOpen()
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        // Opening an already-running menu-bar app need not activate it again.
        // Handle the reopen event directly, including when Settings is closed.
        requestPreferencesOpen()
        return false
    }

    @MainActor
    private func requestPreferencesOpen() {
        guard shouldRunApplication,
              !InputSourceSwitcher.isHandlingTemporaryInputWindowActivation,
              NSApp.modalWindow == nil,
              !NSApp.windows.contains(where: { $0.attachedSheet != nil })
        else { return }

        // `open <url>` activates the app a beat *before* it delivers the URL
        // (measured: AppKit calls this ~10–200ms ahead of `application(open:)`),
        // so we can't tell synchronously whether this is a genuine user
        // activation or the side effect of an incoming URL action. Defer by the
        // grace window; a URL action that lands in the meantime records its
        // timestamp and cancels the Preferences open.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.urlActivationGrace) { [weak self] in
            // A save panel, alert, or sheet may have appeared during the grace
            // period. Never raise Settings over an interaction already in progress.
            guard let self, self.shouldRunApplication, self.isReadyForURLs,
                  !InputSourceSwitcher.isHandlingTemporaryInputWindowActivation,
                  NSApp.modalWindow == nil,
                  !NSApp.windows.contains(where: { $0.attachedSheet != nil })
            else { return }
            if Self.shouldSuppressPreferences(lastURLActionAt: self.lastURLActionAt, now: Date()) {
                return
            }
            self.statusItemController.openPreferences()
        }
    }

    /// Handles `inputflow://` URLs delivered by `open` (e.g. for CLI-driven
    /// config import). AppKit calls this on the main thread for both already-running
    /// and freshly-launched instances.
    func application(_: NSApplication, open urls: [URL]) {
        guard shouldRunApplication else { return }
        urls.forEach(handleIncomingURL)
    }

    @MainActor
    func openPreferencesAtFirstLaunch() {
        guard shouldRunApplication, preferencesVM != nil, statusItemController != nil else { return }
        if preferencesVM.preferences.prevInstalledBuildVersion != preferencesVM.preferences.buildVersion {
            statusItemController.openPreferences()
        }
    }

    @MainActor
    func updateInstallVersionInfo() {
        guard shouldRunApplication, preferencesVM != nil else { return }
        preferencesVM.preferences.prevInstalledBuildVersion = preferencesVM.preferences.buildVersion
    }

    @MainActor
    private func handleIncomingURL(_ url: URL) {
        guard shouldRunApplication else { return }
        let action = AppURLAction(url: url)
        guard action != .unsupported else { return }

        // `open` also activates the app; record the moment so the activation it
        // triggers doesn't also pop Preferences on top of the result alert. The
        // queued path re-enters here on drain, re-anchoring the window near the
        // alert.
        lastURLActionAt = Date()

        guard isReadyForURLs else {
            pendingURLs.append(url)
            return
        }

        switch action {
        case .unsupported:
            break // unreachable: guarded out above before activation was suppressed
        case .importInvalidPath:
            presentResultAlert(
                title: "Import Settings Failed".i18n(),
                message: "No valid file path was provided. Use an absolute path, e.g. inputflow://import?path=/path/to/settings.json".i18n(),
                style: .critical
            )
        case let .importSettings(fileURL, silent):
            importSettings(from: fileURL, silent: silent)
        }
    }

    /// Imports a settings backup without the interactive confirmation the GUI
    /// uses — this path is meant for non-interactive provisioning. The current
    /// settings are backed up first so a bad import stays recoverable. When
    /// `silent` is `true` the success alert is skipped (for unattended runs), but
    /// a failure always alerts so it can't pass unnoticed.
    @MainActor
    private func importSettings(from fileURL: URL, silent: Bool) {
        do {
            let backup = try preferencesVM.readSettingsBackup(from: fileURL)
            backUpCurrentSettings()
            try preferencesVM.importSettingsBackup(backup)
            guard !silent else { return }
            presentResultAlert(
                title: "Settings Imported".i18n(),
                message: "Settings Imported Message".i18n(),
                style: .informational
            )
        } catch {
            presentResultAlert(
                title: "Import Settings Failed".i18n(),
                message: error.localizedDescription,
                style: .critical
            )
        }
    }

    /// Best-effort snapshot of the current settings written to Application Support
    /// before a destructive import. Never blocks the import if it fails.
    @MainActor
    private func backUpCurrentSettings() {
        do {
            let data = try preferencesVM.exportSettingsBackupData()
            let directory = try FileManager.default
                .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("InputFlow", isDirectory: true)
                .appendingPathComponent("Backups", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd-HHmmss"
            let fileURL = directory
                .appendingPathComponent("settings-backup-\(formatter.string(from: Date())).json")

            try data.write(to: fileURL, options: .atomic)
            pruneSettingsBackups(in: directory, keeping: 10)
        } catch {
            print("Failed to write pre-import settings backup: \(error.localizedDescription)")
        }
    }

    /// Keeps only the most recent `keeping` pre-import backups so they don't grow
    /// without bound. Best-effort: the timestamped `settings-backup-…json` names
    /// sort chronologically, so this is a lexicographic sort + trim of the tail.
    @MainActor
    private func pruneSettingsBackups(in directory: URL, keeping: Int) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }

        let backups = files
            .filter { $0.lastPathComponent.hasPrefix("settings-backup-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }

        for stale in backups.dropFirst(keeping) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    @MainActor
    private func presentResultAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
