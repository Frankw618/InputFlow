import AXSwift
import Foundation
import WindowFocusKit

typealias Browser = BrowserApplication

extension Browser {
    var displayName: String {
        switch self {
        case .safari: return "Safari"
        case .chrome: return "Google Chrome"
        }
    }

    var preferenceKey: String {
        switch self {
        case .safari: return "isEnableURLSwitchForSafari"
        case .chrome: return "isEnableURLSwitchForChrome"
        }
    }

    func getCurrentTabURL(focusedWindow: UIElement) -> URL? {
        selectedURL(in: focusedWindow.element).map(Self.normalizedTabURL)
    }

    static func normalizedTabURL(_ url: URL) -> URL {
        isNewTab(url) ? .newtab : url
    }
}
