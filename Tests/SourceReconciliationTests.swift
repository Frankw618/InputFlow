import AppKit
import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class SourceReconciliationTests: XCTestCase {
    private enum Reason: Equatable {
        case noChanges, system, specified
    }

    private typealias Action = SourceReconciliationCore.Action<AppKind, String>
    private typealias Snapshot = SourceReconciliationCore.Snapshot<AppKind, String, Reason>

    func testNavigationReconcilesExternalSourceBeforeNotification() {
        let before = browserContext(path: "before")
        let after = browserContext(path: "after")
        XCTAssertEqual(before.getId(), after.getId())
        XCTAssertFalse(before.isSameAppOrWebsite(with: after, detectAddressBar: true))
        let harness = Harness(context: before)

        harness.actual = "RU"
        harness.actions.send(.appChanged(after))
        harness.actions.send(.inputSourceChanged("RU"))
        harness.actions.send(.inputSourceChanged("RU"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .system])
        XCTAssertEqual(harness.state.appKind?.getBrowserInfo()?.url, after.getBrowserInfo()?.url)
        XCTAssertEqual(harness.cached, ["RU"])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testNavigationWithUnchangedSourceDoesNotReportSystemChange() {
        let harness = Harness(context: browserContext(path: "before"))

        harness.actions.send(.appChanged(browserContext(path: "after")))
        harness.actions.send(.inputSourceChanged("EN"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "EN"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .noChanges])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testObservationBeforeNavigationReportsSystemChangeOnlyOnce() {
        let harness = Harness(context: browserContext(path: "before"))

        harness.actual = "RU"
        harness.actions.send(.inputSourceChanged("RU"))
        harness.actions.send(.appChanged(browserContext(path: "after")))
        harness.actions.send(.inputSourceChanged("RU"))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU", "RU"])
        XCTAssertEqual(harness.published.map(\.inputSourceChangeReason), [.noChanges, .system, .noChanges])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testMatchingLiveRuleSkipsSelectionEvenWhenStoredSourceDiffers() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.actual = "RU"
        harness.rule = ("RU", .specified)

        harness.actions.send(.appChanged(browserContext(path: "after")))

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .noChanges)
        XCTAssertEqual(harness.cached, ["RU"])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testFailedRuleSelectionReconcilesRepeatedActualSource() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()
        harness.rule = ("FR", .specified)

        // A selection can fail while macOS continues reporting the same source
        // it reported before the request. That repeated observation must repair
        // the optimistic state and cache rather than being filtered upstream.
        harness.actions.send(.appChanged(browserContext(path: "after")))
        XCTAssertEqual(harness.state.inputSource, "FR")
        harness.observe()

        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "FR", "EN"])
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["FR"])
        XCTAssertEqual(harness.cached, ["FR", "EN"])
    }

    func testManualSourceObservationUpdatesCacheWithoutSelectingAgain() {
        let harness = Harness(context: browserContext(path: "before"))
        harness.observe()

        harness.actual = "ZH"
        harness.observe()
        harness.observe()

        XCTAssertEqual(harness.state.inputSource, "ZH")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.cached, ["ZH"])
        XCTAssertTrue(harness.selected.isEmpty)
    }

    func testAppNavigationRestoresTheManuallyChosenSource() {
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<String, String>>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "EN"
        var history = ["A": "EN", "B": "FR"]
        var selected: [String] = []
        var current = SourceReconciliationCore.Snapshot(
            appKind: "A", inputSource: "EN", inputSourceChangeReason: Reason.noChanges
        )
        let subscription = SourceReconciliationCore.states(
            actions: actions.publisher,
            initial: current,
            dependencies: {
                SourceReconciliationCore.Dependencies(
                    readActual: { actual },
                    rule: { context in history[context].map { ($0, Reason.specified) } },
                    select: { source, _ in
                        actual = source
                        selected.append(source)
                    },
                    cache: { context, source in history[context] = source },
                    noChanges: Reason.noChanges,
                    system: Reason.system
                )
            },
            sameContext: ==
        )
        .sink { current = $0 }
        defer { subscription.cancel() }

        actions.send(.start)
        actual = "ZH"
        actions.send(.inputSourceChanged(actual))
        actions.send(.appChanged("B"))
        actions.send(.appChanged("A"))

        XCTAssertEqual(selected, ["FR", "ZH"])
        XCTAssertEqual(history, ["A": "ZH", "B": "FR"])
        XCTAssertEqual(current.appKind, "A")
        XCTAssertEqual(current.inputSource, "ZH")
    }

    func testPublishedFeedbackWaitsUntilCurrentAssignmentFinishes() {
        let harness = Harness(context: browserContext(path: "before"))
        var callbacks: [String] = []
        let subscription = harness.$state.dropFirst().sink { snapshot in
            callbacks.append("begin \(snapshot.inputSource)")
            if snapshot.inputSource == "RU" {
                harness.actions.send(.inputSourceChanged("UA"))
            }
            callbacks.append("end \(snapshot.inputSource)")
        }
        defer { subscription.cancel() }

        harness.rule = ("RU", .specified)
        harness.actions.send(.appChanged(browserContext(path: "after")))

        XCTAssertEqual(callbacks, ["begin RU", "end RU", "begin UA", "end UA"])
        XCTAssertEqual(harness.published.map(\.inputSource), ["EN", "RU", "UA"])
        XCTAssertEqual(harness.state.inputSource, "UA")
        XCTAssertEqual(harness.state.inputSourceChangeReason, .system)
        XCTAssertEqual(harness.selected, ["RU"])
        XCTAssertEqual(harness.cached, ["RU", "UA"])
    }

    private func browserContext(path: String) -> AppKind {
        .browser(
            app: NSRunningApplication.current,
            info: (
                focusedElement: nil,
                isFocusOnInputContainer: true,
                url: URL(string: "https://example.com/\(path)"),
                rule: nil,
                isFocusedOnAddressBar: false
            )
        )
    }

    @MainActor
    private final class Harness {
        let actions = SourceReconciliationCore.SerializedActionRelay<Action>(
            onFault: { XCTFail("Unexpected action relay fault: \($0)") }
        )
        var actual = "EN"
        var rule: (inputSource: String, reason: Reason)?
        var selected: [String] = []
        var cached: [String] = []
        var published: [Snapshot] = []
        @Published private(set) var state: Snapshot
        private let tokens = PassthroughSubject<Void, Never>()
        private var observations: AnyCancellable?

        init(context: AppKind) {
            state = Snapshot(appKind: context, inputSource: "EN", inputSourceChangeReason: .noChanges)
            SourceReconciliationCore.states(
                actions: actions.publisher,
                initial: state,
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return SourceReconciliationCore.Dependencies(
                        readActual: { self.actual },
                        rule: { _ in self.rule },
                        select: { source, _ in self.selected.append(source) },
                        cache: { _, source in self.cached.append(source) },
                        noChanges: .noChanges,
                        system: .system
                    )
                },
                sameContext: { $0.isSameAppOrWebsite(with: $1, detectAddressBar: true) }
            )
            .handleEvents(receiveOutput: { [weak self] in self?.published.append($0) })
            .assign(to: &$state)
            observations = SourceReconciliationCore.observations(
                tokens: tokens.eraseToAnyPublisher(),
                readActual: { [unowned self] in self.actual },
                observed: { _ in }
            )
            .sink { [weak self] in _ = self?.actions.send(.inputSourceChanged($0)) }
            actions.send(.start)
        }

        func observe() {
            tokens.send(())
        }
    }
}
