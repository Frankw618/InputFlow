import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {
    var navigationVM: NavigationVM!
    var inputSourceCoordinator: InputSourceCoordinator!
    var preferencesVM: PreferencesVM!
    var permissionsVM: PermissionsVM!
    var applicationVM: ApplicationVM!
    var inputSourceVM: InputSourceVM!
    var statusItemController: StatusItemController!
    var cursorLagFixModel: CursorLagFixModel!
    var cursorServiceRecoveryModel: CursorServiceRecoveryModel!
    var loginItemModel: LoginItemModel!
    var settingsImportCoordinator: SettingsImportCoordinator!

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
    private var pendingURLs = PendingURLRequests()
    private var isHandlingURLs = false
    private var isPresentingURLWarning = false
    private var preferencesOpenWork: DispatchWorkItem?
    private var preferencesOpenRevision: UInt64 = 0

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
        loginItemModel = LoginItemModel()
        cursorLagFixModel = CursorLagFixModel()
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
        settingsImportCoordinator = SettingsImportCoordinator(
            preferencesVM: preferencesVM,
            loginItemModel: loginItemModel
        )
        applicationVM = ApplicationVM(preferencesVM: preferencesVM)
        inputSourceVM = InputSourceVM()
        inputSourceCoordinator = InputSourceCoordinator(
            preferencesVM: preferencesVM,
            applicationVM: applicationVM,
            inputSourceVM: inputSourceVM
        )
        cursorServiceRecoveryModel = CursorServiceRecoveryModel()

        statusItemController = StatusItemController(
            navigationVM: navigationVM,
            permissionsVM: permissionsVM,
            preferencesVM: preferencesVM,
            applicationVM: applicationVM,
            inputSourceVM: inputSourceVM,
            cursorLagFixModel: cursorLagFixModel,
            cursorServiceRecoveryModel: cursorServiceRecoveryModel,
            loginItemModel: loginItemModel,
            settingsImportCoordinator: settingsImportCoordinator
        )
        statusItemController.onPreferencesClosed = { [weak self] in
            self?.cancelPendingPreferencesOpen()
        }
        openPreferencesAtFirstLaunch()
        updateInstallVersionInfo()

        isReadyForURLs = true
        drainIncomingURLs()
    }

    func applicationWillTerminate(_: Notification) {
        cursorServiceRecoveryModel?.stop()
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

    @MainActor @objc func openPreferences() {
        guard shouldRunApplication, isReadyForURLs,
              NSApp.modalWindow == nil,
              !NSApp.windows.contains(where: { $0.attachedSheet != nil })
        else { return }
        statusItemController.openPreferences()
    }

    @MainActor
    private func requestPreferencesOpen() {
        guard shouldRunApplication,
              NSApp.modalWindow == nil,
              !NSApp.windows.contains(where: { $0.attachedSheet != nil })
        else { return }

        // `open <url>` activates the app a beat *before* it delivers the URL
        // (measured: AppKit calls this ~10–200ms ahead of `application(open:)`),
        // so we can't tell synchronously whether this is a genuine user
        // activation or the side effect of an incoming URL action. Defer by the
        // grace window; a URL action that lands in the meantime records its
        // timestamp and cancels the Preferences open.
        guard preferencesOpenWork == nil else { return }
        let requestedRevision = preferencesOpenRevision
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.preferencesOpenRevision == requestedRevision else { return }
            self.preferencesOpenWork = nil
            // A save panel, alert, or sheet may have appeared during the grace
            // period. Never raise Settings over an interaction already in progress.
            guard self.shouldRunApplication, self.isReadyForURLs,
                  NSApp.modalWindow == nil,
                  !NSApp.windows.contains(where: { $0.attachedSheet != nil })
            else { return }
            if Self.shouldSuppressPreferences(lastURLActionAt: self.lastURLActionAt, now: Date()) {
                return
            }
            self.statusItemController.openPreferences()
        }
        preferencesOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.urlActivationGrace, execute: work)
    }

    /// Handles `inputflow://` URLs delivered by `open` (e.g. for CLI-driven
    /// config import). AppKit calls this on the main thread for both already-running
    /// and freshly-launched instances.
    func application(_: NSApplication, open urls: [URL]) {
        guard shouldRunApplication else { return }
        urls.forEach(enqueueIncomingURL)
        drainIncomingURLs()
    }

    @MainActor
    func openPreferencesAtFirstLaunch() {
        guard shouldRunApplication, preferencesVM != nil, statusItemController != nil else { return }
        guard preferencesVM.preferences.prevInstalledBuildVersion != preferencesVM.preferences.buildVersion else { return }
        // Launch Services may deliver an import URL just after didFinishLaunching.
        // Leave the confirmation in control instead of first raising Settings.
        let requestedRevision = preferencesOpenRevision
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.urlActivationGrace) { [weak self] in
            guard let self, self.preferencesOpenRevision == requestedRevision,
                  self.shouldRunApplication, self.isReadyForURLs,
                  self.lastURLActionAt == nil, self.pendingURLs.isEmpty,
                  NSApp.modalWindow == nil,
                  !NSApp.windows.contains(where: { $0.attachedSheet != nil })
            else { return }
            self.statusItemController.openPreferences()
        }
    }

    @MainActor
    func updateInstallVersionInfo() {
        guard shouldRunApplication, preferencesVM != nil else { return }
        preferencesVM.preferences.prevInstalledBuildVersion = preferencesVM.preferences.buildVersion
    }

    @MainActor
    private func cancelPendingPreferencesOpen() {
        preferencesOpenRevision &+= 1
        preferencesOpenWork?.cancel()
        preferencesOpenWork = nil
    }

    @MainActor
    private func enqueueIncomingURL(_ url: URL) {
        guard shouldRunApplication, !isPresentingURLWarning,
              url.scheme?.lowercased() == AppURLScheme.scheme else { return }
        // Check length before URLComponents allocates decoded query strings.
        guard url.absoluteString.utf8.count <= PendingURLRequests.maximumURLBytes else {
            pendingURLs.append(url)
            return
        }
        guard AppURLAction(url: url) != .unsupported else { return }

        // `open` also activates the app; record the moment so the activation it
        // triggers doesn't also pop Preferences on top of the result alert. The
        // drain refreshes the timestamp near each alert.
        lastURLActionAt = Date()

        pendingURLs.append(url)
    }

    @MainActor
    private func drainIncomingURLs() {
        guard isReadyForURLs, !isHandlingURLs else { return }
        isHandlingURLs = true
        defer { isHandlingURLs = false }
        var processed = 0
        while processed < PendingURLRequests.maximumPerDrain,
              let url = pendingURLs.popFirst() {
            processed += 1
            lastURLActionAt = Date()
            performURLAction(AppURLAction(url: url))
        }
        if pendingURLs.finishDrain() {
            isPresentingURLWarning = true
            defer { isPresentingURLWarning = false }
            presentResultAlert(title: "Import Request Limit Reached".i18n(),
                               message: "Import Request Limit Message".i18n(), style: .warning)
        }
    }

    @MainActor
    private func performURLAction(_ action: AppURLAction) {
        switch action {
        case .unsupported:
            break // unreachable: guarded out above before activation was suppressed
        case .importInvalidPath:
            presentResultAlert(
                title: "Import Settings Failed".i18n(),
                message: "No valid file path was provided. Use an absolute path, e.g. inputflow://import?path=/path/to/settings.json".i18n(),
                style: .critical
            )
        case let .importSettings(fileURL, _):
            // The legacy silent flag remains parseable, but never bypasses the
            // confirmation, recovery backup, or result of an import.
            settingsImportCoordinator.requestImport(from: fileURL)
        }
    }

    deinit { preferencesOpenWork?.cancel() }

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
