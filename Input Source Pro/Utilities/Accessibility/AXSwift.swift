import AXSwift
import Cocoa

extension UIElement {
    static func isInputContainer(_ element: UIElement?) -> Bool {
        guard let element, let role = try? element.role() else { return false }
        return role == .textArea || role == .textField || role == .comboBox
    }

}
