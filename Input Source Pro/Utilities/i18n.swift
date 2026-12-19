import Foundation

extension String {
    func i18n() -> String {
        #if DEBUG
            let fallback = "**\(self)**"
        #else
            let fallback = self
        #endif

        return NSLocalizedString(
            self,
            tableName: "Localizable",
            value: fallback,
            comment: ""
        )
    }
}
