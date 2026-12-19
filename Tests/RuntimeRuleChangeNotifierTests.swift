import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class RuntimeRuleChangeNotifierTests: XCTestCase {
    private var cancellables: Set<AnyCancellable> = []

    override func tearDown() {
        cancellables.removeAll()
        super.tearDown()
    }

    func testChangesDoesNotEmitInitialVersion() {
        let notifier = RuntimeRuleChangeNotifier()
        var emissionCount = 0

        notifier.changes
            .sink { emissionCount += 1 }
            .store(in: &cancellables)

        XCTAssertEqual(emissionCount, 0)
    }

    func testNotifyIncrementsVersionAndEmitsChange() {
        let notifier = RuntimeRuleChangeNotifier()
        var emissionCount = 0

        notifier.changes
            .sink { emissionCount += 1 }
            .store(in: &cancellables)

        notifier.notify()
        notifier.notify()

        XCTAssertEqual(notifier.version, 2)
        XCTAssertEqual(emissionCount, 2)
    }

    func testRevisionCleanupFinishesBeforeObserversCanValidateHistory() {
        let cache = AppKeyboardCache()
        cache.save(key: "site", context: .init(bundleID: "browser", websiteURL: URL(string: "https://example.com")), inputSourceID: "ZH")
        cache.prune { _, _ in nil }
        XCTAssertNil(cache.sourceID(for: "site"))

        let notifier = RuntimeRuleChangeNotifier()
        var observedSource: String?
        var receivedChange = false
        notifier.changes.sink {
            receivedChange = true
            // A current context is allowed to revalidate same-revision data,
            // but never history unresolved by the preceding revision.
            observedSource = cache.sourceID(for: "site", validatedForCurrentPolicy: true)
        }.store(in: &cancellables)
        notifier.notify(beforePublishing: {
            cache.prune { _, _ in true }
        })

        XCTAssertTrue(receivedChange)
        XCTAssertNil(observedSource)
        XCTAssertNil(cache.sourceID(for: "site", validatedForCurrentPolicy: true))
    }
}
