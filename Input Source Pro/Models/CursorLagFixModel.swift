import Combine
import CryptoKit
import Darwin
import Foundation

@MainActor
final class CursorLagFixService {
    enum Value: String, Codable, Sendable {
        case missing, enabled, disabled
    }

    struct Setting: Equatable, Sendable {
        let value: Value
        let hasFlagDictionary: Bool
        let fingerprint: String?
    }

    struct Status {
        let setting: Setting
        let hasRestorationSnapshot: Bool
    }

    struct Request: Sendable {
        let fileURL: URL
        let before: Setting
        let desired: Value
    }

    /// The command failed after it could have changed the feature flag. Keep
    /// the failure visible while carrying the restart obligation to the UI.
    struct IncompleteChangeError: LocalizedError {
        let underlyingError: Error

        var errorDescription: String? {
            "Cursor Fix Setting May Have Changed".i18n() + "\n\n" + underlyingError.localizedDescription
        }
    }

    enum Failure: LocalizedError {
        case invalidFile, invalidSnapshot, cancelled, verificationFailed
        case rejectedBeforeWrite(String)
        case commandFailed(String)

        var definitelyDidNotWrite: Bool {
            switch self {
            case .cancelled, .rejectedBeforeWrite: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .invalidFile: return "Cursor Fix Invalid File".i18n()
            case .invalidSnapshot: return "Cursor Fix Invalid Snapshot".i18n()
            case .cancelled: return "Cursor Fix Authorization Cancelled".i18n()
            case .verificationFailed: return "Cursor Fix Verification Failed".i18n()
            case let .rejectedBeforeWrite(detail):
                return "Cursor Fix Change Rejected".i18n() + "\n" + detail
            case let .commandFailed(detail):
                return "Cursor Fix Command Failed".i18n() + "\n" + detail
            }
        }
    }

    static let systemURL = URL(fileURLWithPath: "/Library/Preferences/FeatureFlags/Domain/UIKit.plist")
    static let snapshotKey = "cursorLagFixOriginalEnabled"
    private let fileURL: URL
    private let defaults: UserDefaults
    private let runner: (Request) async throws -> Void

    init(
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        runner: ((Request) async throws -> Void)? = nil
    ) {
        self.fileURL = fileURL ?? Self.systemURL
        self.defaults = defaults
        self.runner = runner ?? Self.runAuthorized
    }

    func status() throws -> Status {
        Status(setting: try readSetting(), hasRestorationSnapshot: try originalValue() != nil)
    }

    func setEnabled(_ enabled: Bool) async throws -> (status: Status, changed: Bool) {
        let before = try readSetting()
        let original = try originalValue()
        let desired: Value = enabled ? .disabled : (original ?? .missing)
        guard before.value != desired else {
            if !enabled { defaults.removeObject(forKey: Self.snapshotKey) }
            return (try status(), false)
        }

        // Save before authorization: a crash after the privileged write must not
        // lose the value needed to restore this machine's original setting.
        let createdSnapshot = enabled && original == nil
        if createdSnapshot {
            defaults.set(try JSONEncoder().encode(before.value), forKey: Self.snapshotKey)
        }
        do {
            try await runner(Request(fileURL: fileURL, before: before, desired: desired))
            let after = try readSetting()
            guard after.value == desired else { throw Failure.verificationFailed }
            if !enabled { defaults.removeObject(forKey: Self.snapshotKey) }
            return (try status(), true)
        } catch {
            let definitelyDidNotWrite = (error as? Failure)?.definitelyDidNotWrite == true
            let after = try? readSetting()
            // Preserve recovery information after a partial/uncertain write.
            if createdSnapshot {
                if definitelyDidNotWrite {
                    defaults.removeObject(forKey: Self.snapshotKey)
                } else if after == before {
                    defaults.removeObject(forKey: Self.snapshotKey)
                }
            }
            // Compare only the cursor flag, not unrelated keys or plist format.
            // An unreadable result must not silently lose a possible restart.
            if !definitelyDidNotWrite, after == nil || after?.value != before.value {
                throw IncompleteChangeError(underlyingError: error)
            }
            throw error
        }
    }

    private func originalValue() throws -> Value? {
        guard let object = defaults.object(forKey: Self.snapshotKey) else { return nil }
        guard let data = object as? Data,
              let value = try? JSONDecoder().decode(Value.self, from: data)
        else { throw Failure.invalidSnapshot }
        return value
    }

    private func readSetting() throws -> Setting {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Setting(value: .missing, hasFlagDictionary: false, fingerprint: nil)
        }
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = root as? [String: Any]
        else { throw Failure.invalidFile }
        let fingerprint = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard let flag = dictionary["redesigned_text_cursor"] else {
            return Setting(value: .missing, hasFlagDictionary: false, fingerprint: fingerprint)
        }
        guard let flag = flag as? [String: Any] else { throw Failure.invalidFile }
        guard let enabled = flag["Enabled"] else {
            return Setting(value: .missing, hasFlagDictionary: true, fingerprint: fingerprint)
        }
        guard let number = enabled as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { throw Failure.invalidFile }
        return Setting(value: number.boolValue ? .enabled : .disabled,
                       hasFlagDictionary: true, fingerprint: fingerprint)
    }

    static func shellCommand(for request: Request) -> String {
        let file = shellQuote(request.fileURL.path)
        let parent = shellQuote(request.fileURL.deletingLastPathComponent().path)
        var lines = ["set -eu", "umask 022", "file=\(file)"]
        // Reject symlinks before asking privileged tools to follow a path.
        var ancestor = request.fileURL
        while ancestor.path != "/" {
            lines.append("[ ! -L \(shellQuote(ancestor.path)) ] || { echo 'A symbolic link blocks this change.' >&2; exit 64; }")
            ancestor.deleteLastPathComponent()
        }
        if let fingerprint = request.before.fingerprint {
            lines += [
                "[ -f \"$file\" ] || { echo 'The settings file changed. Refresh and try again.' >&2; exit 65; }",
                "actual=$(/usr/bin/shasum -a 256 \"$file\")",
                "[ \"${actual%% *}\" = \(shellQuote(fingerprint)) ] || { echo 'The settings file changed. Refresh and try again.' >&2; exit 65; }",
                "/usr/bin/plutil -lint \"$file\" >/dev/null",
            ]
        } else {
            lines += [
                "[ ! -e \"$file\" ] || { echo 'The settings file changed. Refresh and try again.' >&2; exit 65; }",
                "/bin/mkdir -p \(parent)",
                "(set -C; : > \"$file\")",
                "/usr/bin/plutil -create xml1 \"$file\"",
            ]
        }
        if request.desired == .missing {
            lines.append("/usr/bin/plutil -remove redesigned_text_cursor.Enabled \"$file\"")
        } else {
            if !request.before.hasFlagDictionary {
                lines.append("/usr/bin/plutil -insert redesigned_text_cursor -dictionary \"$file\"")
            }
            let operation = request.before.value == .missing ? "-insert" : "-replace"
            let value = request.desired == .enabled ? "YES" : "NO"
            lines.append("/usr/bin/plutil \(operation) redesigned_text_cursor.Enabled -bool \(value) \"$file\"")
        }
        lines.append("/usr/bin/plutil -lint \"$file\" >/dev/null")
        return lines.joined(separator: "\n")
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func appleScriptLiteral(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }

    static func authorizationScript(for request: Request) -> String {
        """
        try
            do shell script \(appleScriptLiteral(shellCommand(for: request))) with administrator privileges
            return "INPUTFLOW_APPLIED"
        on error errorMessage number errorNumber
            if errorNumber is -128 then return "INPUTFLOW_CANCELLED"
            if errorNumber is 64 or errorNumber is 65 then return "INPUTFLOW_REJECTED:" & errorMessage
            error errorMessage number errorNumber
        end try
        """
    }

    private static func runAuthorized(_ request: Request) async throws {
        // Injected test paths never reach a real administrator prompt.
        guard request.fileURL == systemURL else { throw Failure.invalidFile }
        let script = authorizationScript(for: request)
        let output = try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
        try validateAuthorizationResult(exitStatus: output.0, output: output.1)
    }

    static func validateAuthorizationResult(exitStatus: Int32, output: String) throws {
        if exitStatus == 0, output == "INPUTFLOW_CANCELLED" { throw Failure.cancelled }
        if exitStatus == 0, output.hasPrefix("INPUTFLOW_REJECTED:") {
            throw Failure.rejectedBeforeWrite(String(output.dropFirst("INPUTFLOW_REJECTED:".count)))
        }
        guard exitStatus == 0, output == "INPUTFLOW_APPLIED" else {
            throw Failure.commandFailed(String(output.suffix(2000)))
        }
    }
}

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
        if let current = bootSessionIdentifier(), pending != Self.unknownBootSession, pending != current {
            defaults.removeObject(forKey: Self.restartBootSessionKey)
            requiresRestart = false
        } else {
            // If the boot identifier cannot be read, preserve the reminder.
            requiresRestart = true
        }
    }
}
