import AppKit
import AXSwift

private let chromeAddressLabels: Set<String> = ["Address and search bar", "地址和搜索栏"]

extension Browser {
    func isFocusOnBrowserAddress(focusedElement: UIElement) throws -> Bool {
        try isBrowserAddress(read: focusedElement.browserAttribute, isInPage: focusedElement.isInsideWebArea)
    }

    func isBrowserAddress(read: (String) throws -> Any?, isInPage: () -> Bool) throws -> Bool {
        func value<T>(_ key: String, as: T.Type) throws -> T? {
            guard let raw = try read(key) else { return nil }
            guard let typed = raw as? T else { throw AXError.illegalArgument }
            return typed
        }

        do {
            switch self {
            case .Safari:
                return try value(Attribute.identifier.rawValue, as: String.self) == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
            case .Chrome:
                let classes = try value("AXDOMClassList", as: [String].self) ?? []
                guard classes.contains("OmniboxViewViews") else { return false }
                // Either label can establish a positive match. A timeout on
                // one must not discard a match on the other.
                var failure: Error?
                var hasLabel = false
                for key in [Attribute.description, .title] {
                    do {
                        guard let text = try value(key.rawValue, as: String.self), !text.isEmpty else { continue }
                        if chromeAddressLabels.contains(text) { return true }
                        hasLabel = true
                    } catch {
                        failure = error
                    }
                }
                if let failure { throw failure }
                guard hasLabel else { throw AXError.noValue }
                return false
            }
        } catch AXError.noValue {
            if isInPage() { return false }
            throw AXError.noValue
        }
    }
}
