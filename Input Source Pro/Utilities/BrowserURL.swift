import AppKit
import AXSwift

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

    enum AddressDetector {
        case safari, chromium, firefox, arc, vivaldi, opera
    }

    /// Preference names are the legacy UserDefaults keys and version-1 JSON fields.
    var profile: (name: String, detector: AddressDetector, key: String,
                  backup: WritableKeyPath<SettingsBackupPreferences, Bool?>) {
        switch self {
        case .Safari:
            return ("Safari", .safari, "isEnableURLSwitchForSafari", \.isEnableURLSwitchForSafari)
        case .SafariTechnologyPreview:
            return ("Safari Technology Preview", .safari, "isEnableURLSwitchForSafariTechnologyPreview", \.isEnableURLSwitchForSafariTechnologyPreview)
        case .Chrome:
            return ("Chrome", .chromium, "isEnableURLSwitchForChrome", \.isEnableURLSwitchForChrome)
        case .Chromium:
            return ("Chromium", .chromium, "isEnableURLSwitchForChromium", \.isEnableURLSwitchForChromium)
        case .Arc:
            return ("Arc", .arc, "isEnableURLSwitchForArc", \.isEnableURLSwitchForArc)
        case .Edge:
            return ("Edge", .chromium, "isEnableURLSwitchForEdge", \.isEnableURLSwitchForEdge)
        case .Brave:
            return ("Brave", .chromium, "isEnableURLSwitchForBrave", \.isEnableURLSwitchForBrave)
        case .BraveBeta:
            return ("Brave Beta", .chromium, "isEnableURLSwitchForBraveBeta", \.isEnableURLSwitchForBraveBeta)
        case .BraveNightly:
            return ("Brave Nightly", .chromium, "isEnableURLSwitchForBraveNightly", \.isEnableURLSwitchForBraveNightly)
        case .Vivaldi:
            return ("Vivaldi", .vivaldi, "isEnableURLSwitchForVivaldi", \.isEnableURLSwitchForVivaldi)
        case .Opera:
            return ("Opera", .opera, "isEnableURLSwitchForOpera", \.isEnableURLSwitchForOpera)
        case .Thorium:
            return ("Thorium", .chromium, "isEnableURLSwitchForThorium", \.isEnableURLSwitchForThorium)
        case .Firefox:
            return ("Firefox", .firefox, "isEnableURLSwitchForFirefox", \.isEnableURLSwitchForFirefox)
        case .FirefoxDeveloperEdition:
            return ("Firefox Developer Edition", .firefox, "isEnableURLSwitchForFirefoxDeveloperEdition", \.isEnableURLSwitchForFirefoxDeveloperEdition)
        case .FirefoxNightly:
            return ("Firefox Nightly", .firefox, "isEnableURLSwitchForFirefoxNightly", \.isEnableURLSwitchForFirefoxNightly)
        case .Zen:
            return ("Zen", .firefox, "isEnableURLSwitchForZen", \.isEnableURLSwitchForZen)
        case .Dia:
            return ("Dia", .chromium, "isEnableURLSwitchForDia", \.isEnableURLSwitchForDia)
        case .Helium:
            return ("Helium", .chromium, "isEnableURLSwitchForHelium", \.isEnableURLSwitchForHelium)
        }
    }

    var displayName: String { profile.name }

    func isEnabled(in preferences: Preferences) -> Bool {
        preferences[self]
    }
}

extension Browser {
    func getCurrentTabURL(focusedWindow: UIElement) -> URL? {
        guard let windowElement = Element.initialize(rawElement: focusedWindow.element),
              let webArea = QueryWebAreaService(windowElement: windowElement).perform(),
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
