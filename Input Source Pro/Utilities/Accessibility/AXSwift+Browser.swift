import AXSwift
import Cocoa
import WindowFocusKit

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
        return WebAreaSearch.containing(
            element, maxHops: 12,
            isCurrent: { ProcessInfo.processInfo.systemUptime < deadline },
            role: { node in
                AXUIElementSetMessagingTimeout(node, 0.03)
                return AXWindowReader.attribute(node, kAXRoleAttribute).string
            },
            parent: { AXWindowReader.attribute($0, kAXParentAttribute).element }
        ) != nil
    }
}
