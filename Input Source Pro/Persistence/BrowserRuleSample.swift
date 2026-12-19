import Foundation

/// Only automatic Domain creation and explicit maintenance use this projection.
/// Test samples typed in the editor and runtime URL-REGEX input remain intact.
enum BrowserRuleSample {
    static func origin(of url: URL) -> String? {
        guard let parsed = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parsed.scheme, let host = parsed.percentEncodedHost, !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.percentEncodedHost = host
        origin.port = parsed.port
        return origin.string
    }

    static func testURL(_ sample: String) -> URL? {
        guard !sample.isEmpty else { return nil }
        if let url = URL(string: sample), let scheme = url.scheme?.lowercased(),
           sample.lowercased().hasPrefix(scheme + "://") || ["about", "view-source", "data", "blob"].contains(scheme) {
            return url
        }
        return URL(string: "http://" + sample)
    }
}
