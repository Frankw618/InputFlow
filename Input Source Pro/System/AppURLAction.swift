import Foundation

/// The custom URL scheme InputFlow registers (see `CFBundleURLTypes` in
/// `Info.plist`). Used to trigger actions from the command line, e.g.
/// `open "inputflow://import?path=/path/to/settings.json"`.
enum AppURLScheme {
    static let scheme = "inputflow"
}

/// Modal dialogs can admit more URL events through AppKit's nested run loop.
/// Bound both retained requests and work in one drain; repeated pending URLs
/// share one confirmation. No setting is changed merely by admission.
struct PendingURLRequests {
    enum Admission: Equatable { case queued, duplicate, rejected }
    static let maximumPending = 16
    static let maximumPerDrain = 32
    static let maximumURLBytes = 16 * 1024
    private var urls: [URL] = []
    private(set) var overflowed = false
    var isEmpty: Bool { urls.isEmpty }

    @discardableResult
    mutating func append(_ url: URL) -> Admission {
        guard url.absoluteString.utf8.count <= Self.maximumURLBytes else {
            overflowed = true
            return .rejected
        }
        if urls.contains(url) { return .duplicate }
        guard urls.count < Self.maximumPending else {
            overflowed = true
            return .rejected
        }
        urls.append(url)
        return .queued
    }

    mutating func popFirst() -> URL? {
        guard !urls.isEmpty else { return nil }
        return urls.removeFirst()
    }

    mutating func finishDrain() -> Bool {
        let rejected = overflowed || !urls.isEmpty
        urls.removeAll()
        overflowed = false
        return rejected
    }
}

/// The parsed meaning of an incoming `inputflow://` URL.
///
/// Parsing never throws: URLs that aren't ours resolve to `.unsupported`, and a
/// recognized `import` action with no usable `path` resolves to
/// `.importInvalidPath`, so the caller can surface a helpful error instead of
/// failing silently.
enum AppURLAction: Equatable {
    /// Not an `inputflow` URL, or an unrecognized action — ignore silently.
    case unsupported
    /// An `import` action whose `path` query item was missing, empty, or — after
    /// tilde expansion — not an absolute path (see `path(from:)`).
    case importInvalidPath
    /// A well-formed `import` action carrying the settings file to load, plus
    /// the legacy silent flag. The flag remains parseable for old callers, but
    /// imports always require confirmation and report their result.
    case importSettings(fileURL: URL, silent: Bool)

    init(url: URL) {
        guard url.scheme?.lowercased() == AppURLScheme.scheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            self = .unsupported
            return
        }

        switch Self.action(from: components) {
        case "import":
            guard let path = Self.path(from: components) else {
                self = .importInvalidPath
                return
            }
            // `URL(fileURLWithPath:)` (not `URL(string:)`) so paths with spaces
            // and other non-URL characters resolve to a valid `file://` URL.
            self = .importSettings(
                fileURL: URL(fileURLWithPath: path),
                silent: Self.silent(from: components)
            )
        default:
            self = .unsupported
        }
    }

    /// The action name, tolerating both the host form
    /// (`inputflow://import?...`) and the path form
    /// (`inputflow:import?...` / `inputflow:///import?...`). Only the
    /// first segment is the action; any trailing path (`.../import/extra`) is
    /// ignored, so a recognized action with extra junk still resolves.
    private static func action(from components: URLComponents) -> String {
        if let host = components.host, !host.isEmpty {
            return host.lowercased()
        }
        let firstPathComponent = components.path
            .split(separator: "/")
            .first
            .map(String.init) ?? ""
        return firstPathComponent.lowercased()
    }

    /// The `path` query item, expanded and validated. `URLComponents` already
    /// percent-decodes the value, so it must not be decoded again. A leading `~`
    /// is expanded. Returns `nil` when the item is absent, empty, or — after
    /// expansion — not an absolute path: a GUI app launched via `open` runs with
    /// CWD `/`, so a relative path could never resolve to what the caller meant.
    private static func path(from components: URLComponents) -> String? {
        guard let raw = components.queryItems?
            .first(where: { $0.name == "path" })?
            .value,
            !raw.isEmpty
        else {
            return nil
        }
        let expanded = (raw as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        return expanded
    }

    /// The `silent` query flag. `true` only for an explicit `silent=1` or
    /// `silent=true` (case-insensitive); absent, empty, or any other value is
    /// `false`. This value is retained only for parsing compatibility; it does
    /// not bypass the interactive import coordinator.
    private static func silent(from components: URLComponents) -> Bool {
        guard let raw = components.queryItems?
            .first(where: { $0.name == "silent" })?
            .value?
            .lowercased()
        else {
            return false
        }
        return raw == "1" || raw == "true"
    }
}
