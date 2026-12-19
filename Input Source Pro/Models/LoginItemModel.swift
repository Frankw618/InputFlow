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

        var errorDescription: String? { "Login Item Status Not Confirmed".i18n() }
    }

    @Published private(set) var status: Status
    @Published private(set) var errorMessage: String?
    @Published private(set) var isBusy = false

    var isEnabled: Bool { status == .enabled }
    var isRequested: Bool { status.isRequested }

    private let readStatus: () -> Status
    private let changeRegistration: (Bool) throws -> Void
    private var subscriptions = Set<AnyCancellable>()

    init(
        readStatus: (() -> Status)? = nil,
        changeRegistration: ((Bool) throws -> Void)? = nil,
        observeLifecycle: Bool = true
    ) {
        let reader = readStatus ?? Self.systemStatus
        self.readStatus = reader
        self.changeRegistration = changeRegistration ?? { enabled in
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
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
        switch SMAppService.mainApp.status {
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
            guard status != .unavailable else { throw Failure.statusNotConfirmed }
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
        SMAppService.openSystemSettingsLoginItems()
    }
}
