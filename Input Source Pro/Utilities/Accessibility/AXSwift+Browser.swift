import AXSwift
import Cocoa

extension UIElement {
    /// AXSwift maps both an unsupported attribute and a temporarily empty
    /// attribute to nil. Browser focus needs the original AX status.
    func browserAttribute(_ name: String) throws -> Any? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        if status == .attributeUnsupported { return nil }
        guard status == .success else { throw status }
        guard let value else { throw AXError.noValue }
        return value
    }

    /// A web content field need not expose an identifier. Only walk parents
    /// for a missing value, under a separate short budget on the page worker.
    func isInsideWebArea() -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.05
        var node = self
        for _ in 0..<12 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            AXUIElementSetMessagingTimeout(node.element, 0.03)
            guard let role: String = try? node.attribute(.role) else { return false }
            if role == "AXWebArea" { return true }
            guard role != "AXWindow", role != "AXToolbar",
                  ProcessInfo.processInfo.systemUptime < deadline,
                  let parent: UIElement = try? node.attribute(.parent), parent != node else { return false }
            node = parent
        }
        return false
    }
}
