import AppKit
import Combine
import ServiceManagement

@MainActor
final class LoginItemModel: ObservableObject {
    enum Status: Equatable {
        case enabled, notRegistered, requiresApproval, unavailable

        var isRequested: Bool { self == .enabled || self == .requiresApproval }
    }

    enum Failure: LocalizedError {
        case statusNotConfirmed
        case installedCopyRequired

        var errorDescription: String? {
            switch self {
            case .statusNotConfirmed: return "Login Item Status Not Confirmed".i18n()
            case .installedCopyRequired: return "Login Item Installed Copy Required".i18n()
            }
        }
    }

    @Published private(set) var status: Status
    @Published private(set) var errorMessage: String?
    @Published private(set) var isBusy = false

    var isEnabled: Bool { status == .enabled }
    var isRequested: Bool { status.isRequested }

    private let readStatus: () -> Status
    private let changeRegistration: (Bool) throws -> Void
    private var subscriptions = Set<AnyCancellable>()

    static func allowsSystemAccess(bundleURL: URL, bundleIdentifier: String?, isTestHost: Bool) -> Bool {
        let installedPath = "/Applications/InputFlow.app"
        return !isTestHost && bundleIdentifier == "com.frank.InputFlow" && bundleURL.isFileURL
            && bundleURL.path == installedPath && bundleURL.resolvingSymlinksInPath().path == installedPath
    }

    private static var canManageLoginItem: Bool {
        allowsSystemAccess(bundleURL: Bundle.main.bundleURL, bundleIdentifier: Bundle.main.bundleIdentifier,
                           isTestHost: AppDelegate.isRunningTests)
    }

    static var unavailableError: Failure {
        canManageLoginItem ? .statusNotConfirmed : .installedCopyRequired
    }

    // Even a status query from another copy can redirect the shared login
    // item to that copy. Check the caller before obtaining the service.
    private static var installedService: SMAppService? {
        guard canManageLoginItem else { return nil }
        return SMAppService.mainApp
    }

    init(
        readStatus: (() -> Status)? = nil,
        changeRegistration: ((Bool) throws -> Void)? = nil,
        observeLifecycle: Bool = true
    ) {
        let reader = readStatus ?? Self.systemStatus
        self.readStatus = reader
        self.changeRegistration = changeRegistration ?? { enabled in
            guard let service = Self.installedService else { throw Self.unavailableError }
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        }
        status = reader()

        // Startup only observes the system; a saved preference cannot silently
        // undo a change made in System Settings.
        if observeLifecycle {
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification))
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &subscriptions)
        }
    }

    static func systemStatus() -> Status {
        guard let service = installedService else { return .unavailable }
        switch service.status {
        case .enabled: return .enabled
        case .notRegistered: return .notRegistered
        case .requiresApproval: return .requiresApproval
        case .notFound: return .unavailable
        @unknown default: return .unavailable
        }
    }

    func refresh() {
        guard !isBusy else { return }
        let latest = readStatus()
        if latest != status { errorMessage = nil }
        status = latest
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) throws -> Status {
        guard !isBusy else { throw Failure.statusNotConfirmed }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            status = readStatus()
            guard status != .unavailable else { throw Self.unavailableError }
            if enabled != status.isRequested {
                try changeRegistration(enabled)
            }
            status = readStatus()
            guard enabled ? status.isRequested : status == .notRegistered else {
                throw Failure.statusNotConfirmed
            }
            return status
        } catch {
            status = readStatus()
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func setRequested(_ enabled: Bool) {
        do { try setEnabled(enabled) } catch { /* Displayed beside the control. */ }
    }

    func openSystemSettings() {
        guard Self.canManageLoginItem else { return }
        SMAppService.openSystemSettingsLoginItems()
    }
}
