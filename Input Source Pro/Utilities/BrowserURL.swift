import AppKit
import AXSwift

enum Browser: String, CaseIterable, Codable, Sendable {
    case Safari = "com.apple.Safari"
    case Chrome = "com.google.Chrome"

    var displayName: String {
        switch self {
        case .Safari: return "Safari"
        case .Chrome: return "Google Chrome"
        }
    }

    var preferenceKey: String {
        switch self {
        case .Safari: return "isEnableURLSwitchForSafari"
        case .Chrome: return "isEnableURLSwitchForChrome"
        }
    }
}

extension Browser {
    func getCurrentTabURL(focusedWindow: UIElement) -> URL? {
        if self == .Chrome {
            // The omnibox suggestion popup can be the first AXWebArea.
            // Only the window's document identifies the actual selected tab.
            AXUIElementSetMessagingTimeout(focusedWindow.element, 0.05)
            let document: String? = try? focusedWindow.attribute(.document)
            return Self.chromeDocumentURL(document)
        }

        guard let windowElement = Element.initialize(rawElement: focusedWindow.element),
              let webArea = QueryWebAreaService(windowElement: windowElement).perform(),
              let url = webArea.url
        else { return nil }

        return Self.normalizedTabURL(url)
    }

    static func chromeDocumentURL(_ document: String?) -> URL? {
        guard let document, let url = URL(string: document, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), scheme != "chrome-extension" else { return nil }
        return normalizedTabURL(url)
    }

    static func normalizedTabURL(_ url: URL) -> URL {
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased()
        if scheme == "favorites"
            || (scheme == "chrome" && ["newtab", "new-tab-page"].contains(host ?? "")) {
            return .newtab
        }
        // Preserve fragments and query strings for URL-REGEX rules. A normal
        // webpage mentioning an internal URL is not itself a new-tab page.
        return url
    }
}
