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

/// Only the documented import endpoint is actionable. Query arguments can
/// name a file but can never change confirmation or recovery requirements.
enum AppURLAction: Equatable {
    case unsupported
    case importInvalidPath
    case importSettings(fileURL: URL)

    init(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == AppURLScheme.scheme,
              components.host?.lowercased() == "import",
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty || components.path == "/"
        else { self = .unsupported; return }

        let paths = components.queryItems?.filter { $0.name == "path" } ?? []
        guard paths.count == 1, let raw = paths[0].value, !raw.isEmpty, !raw.utf8.contains(0) else {
            self = .importInvalidPath
            return
        }
        // URLComponents has already percent-decoded the path.
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { self = .importInvalidPath; return }
        self = .importSettings(fileURL: URL(filePath: path, directoryHint: .notDirectory))
    }
}
