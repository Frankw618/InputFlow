import XCTest
@testable import Input_Source_Pro

final class WebAreaTraversalTests: XCTestCase {
    private enum Failure: Error { case illegalArgument, unavailable }

    private struct Node: Equatable {
        let id: String
        let role: String
        let url: URL?
    }

    func testSafariEmptyStaticTextDoesNotAbortFindingWebPage() {
        let url = URL(string: "https://www.bilibili.com/video/example")!
        let window = Node(id: "window", role: "AXWindow", url: nil)
        let web = Node(id: "web", role: "AXWebArea", url: url)
        let leaf = Node(id: "leaf", role: "AXStaticText", url: nil)
        var rangeReads: [String] = []

        let result = BoundedWebAreaTraversal.first(
            root: window, now: { 0 }, read: { $0 },
            matches: { QueryWebAreaService.isWebArea(role: $0.role, url: $0.url) },
            children: { node, _, maximum in
                let children = node == window ? [web, leaf] : []
                return try QueryWebAreaService.readChildren(
                    role: node.role, maximum: maximum, count: { children.count },
                    values: { requested in
                        rangeReads.append(node.id)
                        // Safari returns illegalArgument for index 0 on an empty AXChildren array.
                        guard !children.isEmpty else { throw Failure.illegalArgument }
                        return Array(children.prefix(requested))
                    }
                )
            }
        )

        XCTAssertEqual(result?.url, url)
        XCTAssertEqual(rangeReads, ["window"])
    }

    func testUnavailableChildDoesNotDiscardPendingWebPage() {
        let result = BoundedWebAreaTraversal.first(
            root: "window", now: { 0 }, read: { $0 }, matches: { $0 == "web" },
            children: { node, _, _ in
                if node == "unavailable" { throw Failure.unavailable }
                return node == "window" ? ["web", "unavailable"] : []
            }
        )

        XCTAssertEqual(result, "web")
    }

    func testURLLessWebAreaSkipsEmbeddedFrameAndFindsValidSibling() {
        let url = URL(string: "https://www.reddit.com/")!
        let window = Node(id: "window", role: "AXWindow", url: nil)
        let web = Node(id: "web", role: "AXWebArea", url: url)
        let empty = Node(id: "empty", role: "AXWebArea", url: nil)
        let iframe = Node(id: "iframe", role: "AXWebArea", url: URL(string: "https://ads.example.com/"))
        var countReads: [String] = []

        let result = BoundedWebAreaTraversal.first(
            root: window, now: { 0 }, read: { $0 },
            matches: { QueryWebAreaService.isWebArea(role: $0.role, url: $0.url) },
            children: { node, _, maximum in
                let children = node == window ? [web, empty] : [iframe]
                return QueryWebAreaService.readChildren(
                    role: node.role, maximum: maximum,
                    count: { countReads.append(node.id); return children.count },
                    values: { Array(children.prefix($0)) }
                )
            }
        )

        XCTAssertEqual(result?.url, url)
        XCTAssertEqual(countReads, ["window"])
    }

    func testAddressBarToolbarSuggestionsNeverConsumeTheSelectedPagesBudget() {
        var inspected: [String] = []
        let result = BoundedWebAreaTraversal.first(
            root: "AXWindow", limits: .init(maxNodes: 5, maxDepth: 4, maxDuration: 1),
            read: { $0 }, matches: { $0 == "AXWebArea" || $0 == "suggestion" },
            children: { node, role, maximum in
                let items = node == "AXWindow" ? ["AXTabGroup", "AXToolbar"] :
                    (node == "AXToolbar" ? Array(repeating: "suggestion", count: 95) : ["AXWebArea"])
                return QueryWebAreaService.readChildren(
                    role: role, maximum: maximum,
                    count: { inspected.append(node); return items.count },
                    values: { Array(items.prefix($0)) }
                )
            }
        )
        XCTAssertEqual(result, "AXWebArea")
        XCTAssertEqual(inspected, ["AXWindow", "AXTabGroup"])
    }

    func testChildReadsRespectAvailableCountAndRemainingBudget() {
        var requestedCounts: [Int] = []
        for (available, maximum) in [(2, 255), (500, 3)] {
            let children: [Int] = QueryWebAreaService.readChildren(
                role: "AXGroup", maximum: maximum, count: { available },
                values: { requestedCounts.append($0); return Array(0..<$0) }
            )
            XCTAssertEqual(children.count, min(available, maximum))
        }
        XCTAssertEqual(requestedCounts, [2, 3])
    }

    func testUnavailableChildCountStillAttemptsBoundedRead() {
        var requestedCount: Int?
        let children: [Int] = QueryWebAreaService.readChildren(
            role: "AXGroup", maximum: 4, count: { nil },
            values: { requestedCount = $0; return [1, 2] }
        )

        XCTAssertEqual(children, [1, 2])
        XCTAssertEqual(requestedCount, 4)
    }

    func testFindsMatchingNodeAndStopsReadingSiblings() {
        var reads: [String] = []
        let result = BoundedWebAreaTraversal.first(
            root: "window", now: { 0 },
            read: { reads.append($0); return $0 },
            matches: { $0 == "web" },
            children: { node, _, _ in node == "window" ? ["unneeded", "web"] : [] }
        )
        XCTAssertEqual(result, "web")
        XCTAssertEqual(reads, ["window", "web"])
    }

    func testCyclesAreVisitedOnlyOnce() {
        var reads: [Int] = []
        let result: Int? = BoundedWebAreaTraversal.first(
            root: 0, now: { 0 }, read: { reads.append($0); return $0 }, matches: { _ in false },
            children: { node, _, _ in node == 0 ? [1] : [0] }
        )
        XCTAssertNil(result)
        XCTAssertEqual(reads, [0, 1])
    }

    func testNodeBudgetCapsReadsAndRequestedChildren() {
        var reads = 0
        var requestedMaximum: [Int] = []
        let result: Int? = BoundedWebAreaTraversal.first(
            root: 0, limits: .init(maxNodes: 4, maxDepth: 20, maxDuration: 1), now: { 0 },
            read: { reads += 1; return $0 }, matches: { _ in false },
            children: { _, _, maximum in
                requestedMaximum.append(maximum)
                return Array(1...1000)
            }
        )
        XCTAssertNil(result)
        XCTAssertEqual(reads, 4)
        XCTAssertEqual(requestedMaximum, [3])
    }

    func testDepthBudgetPreventsReadingDeepDescendants() {
        var reads: [Int] = []
        let result: Int? = BoundedWebAreaTraversal.first(
            root: 0, limits: .init(maxNodes: 100, maxDepth: 1, maxDuration: 1), now: { 0 },
            read: { reads.append($0); return $0 }, matches: { $0 == 2 },
            children: { node, _, _ in [node + 1] }
        )
        XCTAssertNil(result)
        XCTAssertEqual(reads, [0, 1])
    }

    func testTimeBudgetStopsAfterSlowReadWithoutRequestingMoreChildren() {
        var elapsed: TimeInterval = 0
        var childrenRequests = 0
        let result: Int? = BoundedWebAreaTraversal.first(
            root: 0, limits: .init(maxNodes: 100, maxDepth: 20, maxDuration: 0.15), now: { elapsed },
            read: { elapsed += 0.1; return $0 }, matches: { _ in false },
            children: { node, _, _ in childrenRequests += 1; return [node + 1] }
        )
        XCTAssertNil(result)
        XCTAssertEqual(childrenRequests, 1)
        XCTAssertEqual(elapsed, 0.2, accuracy: 0.001)
    }
}
