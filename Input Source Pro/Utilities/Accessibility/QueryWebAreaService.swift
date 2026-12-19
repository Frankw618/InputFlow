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
    ) -> Value? {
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
            // A stale or unreadable leaf must not discard other pending branches.
            guard let next = try? children(node, value, remaining) else { continue }
            pending.append(contentsOf: next.prefix(remaining).map { ($0, depth + 1) })
        }
        return nil
    }
}

final class QueryWebAreaService {
    private let windowElement: Element

    init(windowElement: Element) { self.windowElement = windowElement }

    func perform() -> Element? {
        let root = UIElement(windowElement.rawElement)
        return BoundedWebAreaTraversal.first(
            root: root,
            read: { node in
                node == root ? self.windowElement : Element.initialize(rawElement: node.element)
            },
            matches: { Self.isWebArea(role: $0.role, url: $0.url) },
            children: { node, element, maximum in
                AXUIElementSetMessagingTimeout(node.element, 0.05)
                let attribute: Attribute = (element.role == "AXTable" || element.role == "AXOutline")
                    ? .visibleRows : .children
                return try Self.readChildren(
                    role: element.role, maximum: maximum,
                    count: { try node.valueCountForAttribute(attribute) },
                    values: { try node.valuesForAttribute(attribute, startAtIndex: 0, maxValues: $0) }
                )
            }
        )
    }

    static func isWebArea(role: String, url: URL?) -> Bool {
        guard role == "AXWebArea", let url else { return false }
        return url.scheme?.lowercased() != "chrome-extension"
    }

    static func readChildren<Node>(
        role: String,
        maximum: Int,
        count: () throws -> Int?,
        values: (Int) throws -> [Node]?
    ) rethrows -> [Node] {
        // A page without a readable URL is unknown. Its embedded frames are
        // not a substitute for the top-level page's URL.
        // Safari's address suggestions live under AXToolbar. They can consume
        // the traversal budget before the actual tab's AXWebArea is reached.
        guard role != "AXWebArea", role != "AXToolbar", maximum > 0 else { return [] }
        let available = try count()
        let requested = min(available ?? maximum, maximum)
        // Safari rejects an index-0 range read on an empty AXChildren array.
        guard requested > 0 else { return [] }
        return try values(requested) ?? []
    }
}
