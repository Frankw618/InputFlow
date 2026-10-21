import XCTest
@testable import Input_Source_Pro

final class WebAreaTraversalTests: XCTestCase {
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
