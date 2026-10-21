import AXSwift
import Cocoa

/// Bounds both pending work and synchronous AX reads, even for cyclic trees.
enum BoundedWebAreaTraversal {
    struct Limits {
        var maxNodes = 256
        var maxDepth = 24
        var maxDuration: TimeInterval = 0.15
    }

    static func first<Node: Equatable, Value>(
        root: Node,
        limits: Limits = Limits(),
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        read: (Node) -> Value?,
        matches: (Value) -> Bool,
        children: (Node, Value, Int) throws -> [Node]
    ) rethrows -> Value? {
        guard limits.maxNodes > 0, limits.maxDepth >= 0, limits.maxDuration > 0 else { return nil }
        let deadline = now() + limits.maxDuration
        var pending: [(Node, Int)] = [(root, 0)]
        var visited: [Node] = []
        while let (node, depth) = pending.popLast() {
            guard visited.count < limits.maxNodes, now() < deadline else { return nil }
            guard !visited.contains(node) else { continue }
            visited.append(node)
            guard let value = read(node) else { continue }
            guard now() < deadline else { return nil }
            if matches(value) { return value }
            guard depth < limits.maxDepth else { continue }
            let remaining = limits.maxNodes - visited.count - pending.count
            guard remaining > 0 else { continue }
            let next = try children(node, value, remaining)
            pending.append(contentsOf: next.prefix(remaining).map { ($0, depth + 1) })
        }
        return nil
    }
}

final class QueryWebAreaService {
    private let windowElement: Element

    init(windowElement: Element) { self.windowElement = windowElement }

    func perform() throws -> Element? {
        let root = UIElement(windowElement.rawElement)
        return try BoundedWebAreaTraversal.first(
            root: root,
            read: { node in
                node == root ? self.windowElement : Element.initialize(rawElement: node.element)
            },
            matches: { $0.role == "AXWebArea" && $0.url?.scheme != "chrome-extension" },
            children: { node, element, maximum in
                AXUIElementSetMessagingTimeout(node.element, 0.05)
                let attribute: Attribute = (element.role == "AXTable" || element.role == "AXOutline")
                    ? .visibleRows : .children
                let children: [UIElement]? = try node.valuesForAttribute(attribute, startAtIndex: 0, maxValues: maximum)
                return children ?? []
            }
        )
    }
}
