import Carbon
import Foundation

extension TISInputSource {
    private func getProperty(_ key: CFString) -> AnyObject? {
        guard let value = TISGetInputSourceProperty(self, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue()
    }

    var id: String {
        getProperty(kTISPropertyInputSourceID) as? String ?? ""
    }

    var name: String {
        getProperty(kTISPropertyLocalizedName) as? String ?? id
    }

    var category: String? {
        return getProperty(kTISPropertyInputSourceCategory) as? String
    }

    var isSelectable: Bool {
        return getProperty(kTISPropertyInputSourceIsSelectCapable) as? Bool ?? false
    }

    var isEnabled: Bool {
        return getProperty(kTISPropertyInputSourceIsEnabled) as? Bool ?? false
    }

    var inputModeID: String? {
        return getProperty(kTISPropertyInputModeID) as? String
    }

    var iconImageURL: URL? {
        return getProperty(kTISPropertyIconImageURL) as? URL
    }
}
