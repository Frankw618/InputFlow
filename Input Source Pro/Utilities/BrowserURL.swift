import AppKit
import AXSwift

// Update BrowserThatCanWatchBrowserAddressFocus as well
enum Browser: String, CaseIterable {
    case Safari = "com.apple.Safari"
    case SafariTechnologyPreview = "com.apple.SafariTechnologyPreview"
    case Chrome = "com.google.Chrome"
    case Chromium = "org.chromium.Chromium"
    case Arc = "company.thebrowser.Browser"
    case Edge = "com.microsoft.edgemac"
    case Brave = "com.brave.Browser"
    case BraveBeta = "com.brave.Browser.beta"
    case BraveNightly = "com.brave.Browser.nightly"
    case Vivaldi = "com.vivaldi.Vivaldi"
    case Opera = "com.operasoftware.Opera"
    case Thorium = "org.chromium.Thorium"
    case Firefox = "org.mozilla.firefox"
    case FirefoxDeveloperEdition = "org.mozilla.firefoxdeveloperedition"
    case FirefoxNightly = "org.mozilla.nightly"
    case Zen = "app.zen-browser.zen"
    case Dia = "company.thebrowser.dia"
    case Helium = "net.imput.helium"

    var displayName: String {
        switch self {
        case .Safari:
            return "Safari"
        case .SafariTechnologyPreview:
            return "Safari Technology Preview"
        case .Chrome:
            return "Chrome"
        case .Chromium:
            return "Chromium"
        case .Arc:
            return "Arc"
        case .Edge:
            return "Edge"
        case .Brave:
            return "Brave"
        case .BraveBeta:
            return "Brave Beta"
        case .BraveNightly:
            return "Brave Nightly"
        case .Vivaldi:
            return "Vivaldi"
        case .Opera:
            return "Opera"
        case .Thorium:
            return "Thorium"
        case .Firefox:
            return "Firefox"
        case .FirefoxDeveloperEdition:
            return "Firefox Developer Edition"
        case .FirefoxNightly:
            return "Firefox Nightly"
        case .Zen:
            return "Zen"
        case .Dia:
            return "Dia"
        case .Helium:
            return "Helium"
        }
    }
}

extension Browser {
    func getCurrentTabURL(focusedWindow: UIElement) -> URL? {
        guard let windowElement = Element.initialize(rawElement: focusedWindow.element),
              let webArea = (try? QueryWebAreaService(windowElement: windowElement).perform()),
              let url = webArea.url
        else { return nil }

        return Self.normalizedTabURL(url)
    }

    static func normalizedTabURL(_ url: URL) -> URL {
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased()
        if scheme == "favorites"
            || (scheme == "about" && url.path == "newtab")
            || (scheme == "edge" && host == "newtab")
            || (scheme == "chrome" && ["newtab", "new-tab-page", "vivaldi-webui"].contains(host ?? "")) {
            return .newtab
        }
        // Preserve fragments and query strings for URL-REGEX rules. A normal
        // webpage mentioning an internal URL is not itself a new-tab page.
        return url
    }
}

extension Browser {
    func isEnabled(in preferences: Preferences) -> Bool {
        switch self {
        case .Safari:
            return preferences.isEnableURLSwitchForSafari
        case .SafariTechnologyPreview:
            return preferences.isEnableURLSwitchForSafariTechnologyPreview
        case .Chrome:
            return preferences.isEnableURLSwitchForChrome
        case .Chromium:
            return preferences.isEnableURLSwitchForChromium
        case .Arc:
            return preferences.isEnableURLSwitchForArc
        case .Edge:
            return preferences.isEnableURLSwitchForEdge
        case .Brave:
            return preferences.isEnableURLSwitchForBrave
        case .BraveBeta:
            return preferences.isEnableURLSwitchForBraveBeta
        case .BraveNightly:
            return preferences.isEnableURLSwitchForBraveNightly
        case .Vivaldi:
            return preferences.isEnableURLSwitchForVivaldi
        case .Opera:
            return preferences.isEnableURLSwitchForOpera
        case .Thorium:
            return preferences.isEnableURLSwitchForThorium
        case .Firefox:
            return preferences.isEnableURLSwitchForFirefox
        case .FirefoxDeveloperEdition:
            return preferences.isEnableURLSwitchForFirefoxDeveloperEdition
        case .FirefoxNightly:
            return preferences.isEnableURLSwitchForFirefoxNightly
        case .Zen:
            return preferences.isEnableURLSwitchForZen
        case .Dia:
            return preferences.isEnableURLSwitchForDia
        case .Helium:
            return preferences.isEnableURLSwitchForHelium
        }
    }
}
