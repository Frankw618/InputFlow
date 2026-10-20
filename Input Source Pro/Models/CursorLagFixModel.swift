import Combine
import CryptoKit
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

    enum Failure: LocalizedError {
        case invalidFile, invalidSnapshot, cancelled, verificationFailed
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidFile: return "Cursor Fix Invalid File".i18n()
            case .invalidSnapshot: return "Cursor Fix Invalid Snapshot".i18n()
            case .cancelled: return "Cursor Fix Authorization Cancelled".i18n()
            case .verificationFailed: return "Cursor Fix Verification Failed".i18n()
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
            // Preserve recovery information after a partial/uncertain write.
            if createdSnapshot {
                if case Failure.cancelled = error {
                    defaults.removeObject(forKey: Self.snapshotKey)
                } else if (try? readSetting()) == before {
                    defaults.removeObject(forKey: Self.snapshotKey)
                }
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
        if output.1 == "INPUTFLOW_CANCELLED" { throw Failure.cancelled }
        guard output.0 == 0, output.1 == "INPUTFLOW_APPLIED" else {
            throw Failure.commandFailed(String(output.1.suffix(2000)))
        }
    }
}

@MainActor
final class CursorLagFixModel: ObservableObject {
    @Published private(set) var status: CursorLagFixService.Status?
    @Published private(set) var isBusy = false
    @Published private(set) var requiresRestart = false
    @Published private(set) var errorMessage: String?
    private let service: CursorLagFixService

    init(service: CursorLagFixService? = nil) {
        self.service = service ?? CursorLagFixService()
    }

    var isEnabled: Bool { status?.setting.value == .disabled }

    func refresh() {
        guard !isBusy else { return }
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
            if result.changed { requiresRestart = true }
        } catch {
            let failureMessage = error.localizedDescription
            if case CursorLagFixService.Failure.cancelled = error {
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
}
