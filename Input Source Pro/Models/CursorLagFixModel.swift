import Combine
import Darwin
import Foundation

enum SystemBootSession {
    static func identifier() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        let result = buffer.withUnsafeMutableBufferPointer {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard result == 0 else { return nil }
        return String(cString: buffer)
    }
}

@MainActor
final class CursorLagFixModel: ObservableObject {
    @Published private(set) var status: CursorLagFixService.Status?
    @Published private(set) var isBusy = false
    @Published private(set) var requiresRestart = false
    @Published private(set) var errorMessage: String?
    static let restartBootSessionKey = "cursorLagFixPendingRestartBootSession"
    private static let unknownBootSession = "unknown"
    private let service: CursorLagFixService
    private let defaults: UserDefaults
    private let bootSessionIdentifier: () -> String?

    init(
        service: CursorLagFixService? = nil,
        defaults: UserDefaults = .standard,
        bootSessionIdentifier: @escaping () -> String? = SystemBootSession.identifier
    ) {
        self.service = service ?? CursorLagFixService()
        self.defaults = defaults
        self.bootSessionIdentifier = bootSessionIdentifier
        refreshRestartRequirement()
    }

    var isEnabled: Bool { status?.setting.value == .disabled }

    func refresh() {
        guard !isBusy else { return }
        refreshRestartRequirement()
        do {
            status = try service.status()
            errorMessage = nil
        } catch {
            status = nil
            errorMessage = error.localizedDescription
        }
    }

    func setEnabled(_ enabled: Bool) async {
        guard !isBusy, status != nil else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            let result = try await service.setEnabled(enabled)
            status = result.status
            if result.changed {
                markRestartRequired()
            }
        } catch {
            if error is CursorLagFixService.IncompleteChangeError {
                markRestartRequired()
            }
            let failureMessage = error.localizedDescription
            if (error as? CursorLagFixService.Failure)?.definitelyDidNotWrite == true {
                // Another process may have changed the file during the prompt.
                do {
                    status = try service.status()
                } catch {
                    status = nil
                    errorMessage = failureMessage + "\n" + error.localizedDescription
                    return
                }
            } else {
                status = nil
            }
            errorMessage = failureMessage
        }
    }

    private func markRestartRequired() {
        defaults.set(bootSessionIdentifier() ?? Self.unknownBootSession,
                     forKey: Self.restartBootSessionKey)
        requiresRestart = true
    }

    private func refreshRestartRequirement() {
        guard let pending = defaults.object(forKey: Self.restartBootSessionKey) as? String else {
            requiresRestart = false
            return
        }
        let current = bootSessionIdentifier()
        if let current, !current.isEmpty, pending == Self.unknownBootSession {
            // The first readable boot is a baseline, not evidence of a reboot.
            defaults.set(current, forKey: Self.restartBootSessionKey)
            requiresRestart = true
        } else if let current, !current.isEmpty, pending != Self.unknownBootSession, pending != current {
            defaults.removeObject(forKey: Self.restartBootSessionKey)
            requiresRestart = false
        } else {
            // If the boot identifier cannot be read, preserve the reminder.
            requiresRestart = true
        }
    }
}
