import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class AppsDiffTests: XCTestCase {
    func testAlreadyRunningFloatingApplicationExitClearsHistoryAfterEnhancedModeIsEnabled() {
        let harness = Harness(enhanced: false)
        let regular = Application(instance: 1, bundleID: "regular", isRegular: true)
        let floating = Application(instance: 2, bundleID: "floating", isFloating: true)
        harness.snapshots.send([regular, floating])
        harness.saveHistory(for: "regular")
        harness.saveHistory(for: "floating")

        // The first process-list update after enabling Enhanced Mode is the
        // floating application's exit. It must already be in the baseline.
        harness.isEnhancedModeEnabled = true
        harness.snapshots.send([regular])

        XCTAssertNil(harness.cache.sourceID(for: "floating"))
        XCTAssertNil(harness.cache.sourceID(for: "floating_website"))
        XCTAssertEqual(harness.cache.sourceID(for: "regular"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "regular_website"), "EN")
        XCTAssertEqual(harness.exits, [[], ["floating"]])
    }

    func testEnhancedModeChangesAndUnrelatedLaunchesDoNotEndRunningApplicationsHistory() {
        let harness = Harness(enhanced: true)
        let floating = Application(instance: 1, bundleID: "floating", isFloating: true)
        let unrelated = Application(instance: 2, bundleID: "unrelated", isRegular: true)
        harness.snapshots.send([floating])
        harness.saveHistory(for: "floating")

        harness.isEnhancedModeEnabled = false
        XCTAssertEqual(harness.cache.sourceID(for: "floating"), "ZH")
        harness.snapshots.send([floating, unrelated])
        XCTAssertEqual(harness.cache.sourceID(for: "floating"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "floating_website"), "EN")
        harness.isEnhancedModeEnabled = true
        harness.snapshots.send([floating])

        XCTAssertEqual(harness.cache.sourceID(for: "floating"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "floating_website"), "EN")
        XCTAssertEqual(harness.exits, [[], [], ["unrelated"]])
    }

    func testActivationPolicyChangeDoesNotEndTheSameProcessHistory() {
        let harness = Harness(enhanced: false)
        let regular = Application(instance: 1, bundleID: "app", isRegular: true)
        let accessory = Application(instance: 1, bundleID: "app")
        harness.snapshots.send([regular])
        harness.saveHistory(for: "app")
        harness.snapshots.send([accessory])

        XCTAssertEqual(harness.cache.sourceID(for: "app"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "app_website"), "EN")
        XCTAssertEqual(harness.exits, [[], []])
    }

    func testHistoryLastsUntilTheLastPreviouslyObservedBundleInstanceExits() {
        let harness = Harness(enhanced: false)
        let first = Application(instance: 1, bundleID: "app", isRegular: true)
        let second = Application(instance: 2, bundleID: "app", isRegular: true)
        harness.snapshots.send([first, second])
        harness.saveHistory(for: "app")
        harness.saveHistory(for: "other")
        harness.snapshots.send([second])

        XCTAssertEqual(harness.cache.sourceID(for: "app"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "app_website"), "EN")
        harness.snapshots.send([])

        XCTAssertNil(harness.cache.sourceID(for: "app"))
        XCTAssertNil(harness.cache.sourceID(for: "app_website"))
        XCTAssertEqual(harness.cache.sourceID(for: "other"), "ZH")
        XCTAssertEqual(harness.exits, [[], [], ["app"]])
    }

    func testSameSnapshotRestartClearsOldHistoryButAnOverlappingSurvivorKeepsIt() {
        let harness = Harness(enhanced: false)
        let first = Application(instance: 1, bundleID: "app", isRegular: true)
        let replacement = Application(instance: 2, bundleID: "app", isRegular: true)
        let next = Application(instance: 3, bundleID: "app", isRegular: true)
        harness.snapshots.send([first])
        harness.saveHistory(for: "app")
        harness.snapshots.send([replacement])
        XCTAssertNil(harness.cache.sourceID(for: "app"))
        XCTAssertNil(harness.cache.sourceID(for: "app_website"))

        harness.saveHistory(for: "app")
        harness.snapshots.send([replacement, next])
        harness.snapshots.send([next])
        XCTAssertEqual(harness.cache.sourceID(for: "app"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "app_website"), "EN")
        XCTAssertEqual(harness.exits, [[], ["app"], [], []])
    }

    func testInitialAndRepeatedSnapshotsAndUnidentifiedExitsLeaveHistoryAlone() {
        let harness = Harness(enhanced: false)
        let app = Application(instance: 1, bundleID: "app", isRegular: true)
        let unidentified = Application(instance: 2, bundleID: nil, isRegular: true)
        harness.saveHistory(for: "app")
        harness.snapshots.send([app, app, unidentified])
        harness.snapshots.send([app, unidentified])
        harness.snapshots.send([app])

        XCTAssertEqual(harness.cache.sourceID(for: "app"), "ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "app_website"), "EN")
        XCTAssertEqual(harness.exits, [[], [], []])
    }

    func testExitCleanupCannotBeUndoneByAnOldSourceNotificationBeforeRestart() {
        let old = Application(instance: 1, bundleID: "A")
        let other = Application(instance: 2, bundleID: "B")
        let replacement = Application(instance: 3, bundleID: "A")
        let harness = SwitchingHarness(context: .init(app: old))
        harness.publish([old, other])
        harness.writeHistory(.init(app: old), source: "FR")
        harness.terminate(old)
        harness.publish([other])
        XCTAssertNil(harness.cache.sourceID(for: "A"))

        harness.observe("ZH")
        XCTAssertNil(harness.cache.sourceID(for: "A"), "An exited context must not recreate its cleared history")
        harness.activate(.init(app: other))
        harness.publish([other, replacement])
        harness.activate(.init(app: replacement))

        XCTAssertEqual(harness.actual, "EN", "The new instance must use its default, not the old context's late source")
        XCTAssertNil(harness.cache.sourceID(for: "A"))
    }

    func testExitCleanupCannotBeUndoneByAContextEdgeSourceRead() {
        let old = Application(instance: 1, bundleID: "A")
        let other = Application(instance: 2, bundleID: "B")
        let harness = SwitchingHarness(context: .init(app: old, website: true))
        harness.publish([old, other])
        harness.writeHistory(.init(app: old, website: true), source: "FR")
        harness.terminate(old)
        harness.publish([other])
        XCTAssertNil(harness.cache.sourceID(for: "A_website"))

        // macOS changed source before B's activation and before its TIS notice.
        harness.actual = "ZH"
        harness.activate(.init(app: other))
        XCTAssertNil(harness.cache.sourceID(for: "A_website"))
        XCTAssertEqual(harness.actual, "EN")
    }

    func testTerminatedInstanceCannotSaveOrRemoveASurvivorsHistory() {
        for lateSource in ["ZH", "EN"] {
            let old = Application(instance: 1, bundleID: "app")
            let survivor = Application(instance: 2, bundleID: "app")
            let harness = SwitchingHarness(context: .init(app: old), actual: "DE")
            harness.publish([old, survivor])
            harness.writeHistory(.init(app: survivor), source: "FR")
            harness.terminate(old)
            harness.publish([survivor])
            XCTAssertEqual(harness.cache.sourceID(for: "app"), "FR")

            harness.observe(lateSource)
            XCTAssertEqual(harness.cache.sourceID(for: "app"), "FR")
            harness.activate(.init(app: survivor))
            harness.observe("IT")
            XCTAssertEqual(harness.cache.sourceID(for: "app"), "IT", "A living instance must remain able to update history")
        }
    }

    func testOldInstanceCannotChangeANewInstancesWebsiteHistory() {
        let old = Application(instance: 1, bundleID: "browser")
        let replacement = Application(instance: 2, bundleID: "browser")
        let harness = SwitchingHarness(context: .init(app: old, website: true), actual: "DE")
        harness.publish([old])
        harness.terminate(old)
        harness.publish([replacement])
        harness.writeHistory(.init(app: replacement, website: true), source: "FR")

        harness.observe("EN")
        XCTAssertEqual(harness.cache.sourceID(for: "browser_website"), "FR", "An old context's default must not remove the new history")
        harness.observe("ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "browser_website"), "FR", "An old context's source must not replace the new history")
        harness.activate(.init(app: replacement, website: true))
        harness.observe("IT")
        XCTAssertEqual(harness.cache.sourceID(for: "browser_website"), "IT")
    }

    func testTerminationRejectsLateWritesBeforeTheProcessListCleanupArrives() {
        let old = Application(instance: 1, bundleID: "app")
        let harness = SwitchingHarness(context: .init(app: old))
        harness.publish([old])
        harness.observe("FR")
        harness.terminate(old)
        harness.observe("ZH")
        XCTAssertEqual(harness.cache.sourceID(for: "app"), "FR")

        harness.publish([])
        XCTAssertNil(harness.cache.sourceID(for: "app"))
    }

    private struct Application: Hashable {
        let instance: Int
        let bundleID: String?
        var isRegular = false
        var isFloating = false

        static func == (lhs: Application, rhs: Application) -> Bool {
            lhs.instance == rhs.instance
        }

        func hash(into hasher: inout Hasher) { hasher.combine(instance) }
    }

    private struct Context: Equatable {
        let app: Application
        var website = false

        var key: String { app.bundleID! + (website ? "_website" : "") }
    }

    @MainActor
    private final class SwitchingHarness {
        let snapshots = PassthroughSubject<[Application], Never>()
        let cache = AppKeyboardCache()
        let actions = SourceReconciliationCore.SerializedActionRelay<SourceReconciliationCore.Action<Context, String>>(
            onFault: { XCTFail("Unexpected relay fault: \($0)") }
        )
        var actual: String
        private var terminatedInstances = Set<Int>()
        private var tokens = Set<AnyCancellable>()

        init(context: Context, actual: String = "EN") {
            self.actual = actual
            InputSourceCoordinator.connectHistoryLifetime(
                changes: AppsDiff<Application>.publisher(snapshots: snapshots.eraseToAnyPublisher()),
                bundleIdentifier: { $0.bundleID },
                removeHistory: { [weak self] in self?.cache.remove(byBundleId: $0) }
            ).store(in: &tokens)
            SourceReconciliationCore.states(
                actions: actions.publisher,
                initial: SourceReconciliationCore.Snapshot(appKind: context, inputSource: actual,
                                                           inputSourceChangeReason: false),
                dependencies: { [weak self] in
                    guard let self else { return nil }
                    return SourceReconciliationCore.Dependencies(
                        readActual: { self.actual },
                        rule: { (self.cache.sourceID(for: $0.key) ?? "EN", true) },
                        select: { source, _, _, _ in self.actual = source; return .accepted },
                        cache: self.writeHistory,
                        noChanges: false, system: false
                    )
                },
                sameContext: ==
            ).sink { _ in }.store(in: &tokens)
        }

        func publish(_ apps: [Application]) { snapshots.send(apps) }
        func terminate(_ app: Application) { terminatedInstances.insert(app.instance) }
        func activate(_ context: Context) { actions.send(.appChanged(context)) }
        func observe(_ source: String) {
            actual = source
            actions.send(.inputSourceChanged(source))
        }

        func writeHistory(_ context: Context, source: String) {
            InputSourceCoordinator.cacheObservedSource(
                context: context, source: source,
                isTerminated: { self.terminatedInstances.contains($0.app.instance) },
                write: { context, source in
                    // The production policy may remove history when the actual
                    // source equals its default, as well as save a manual choice.
                    if source == "EN" {
                        self.cache.prune(now: { 0 }, keeping: { key, _ in key != context.key })
                    } else {
                        self.cache.save(key: context.key,
                                        context: .init(bundleID: context.app.bundleID!,
                                                       websiteURL: context.website ? URL(string: "https://example.com") : nil),
                                        inputSourceID: source)
                    }
                }
            )
        }
    }

    @MainActor
    private final class Harness {
        let snapshots = PassthroughSubject<[Application], Never>()
        let cache = AppKeyboardCache()
        // Caller/UI state is deliberately not an input to lifecycle tracking.
        var isEnhancedModeEnabled: Bool
        private(set) var exits: [Set<String>] = []
        private var token: AnyCancellable?

        init(enhanced: Bool) {
            isEnhancedModeEnabled = enhanced
            let changes = AppsDiff<Application>.publisher(
                snapshots: snapshots.eraseToAnyPublisher()
            ).handleEvents(receiveOutput: { [weak self] diff in
                guard let self else { return }
                self.exits.append(diff.exitedBundleIDs(bundleIdentifier: { $0.bundleID }))
            }).eraseToAnyPublisher()
            token = InputSourceCoordinator.connectHistoryLifetime(
                changes: changes, bundleIdentifier: { $0.bundleID },
                removeHistory: { [weak self] in self?.cache.remove(byBundleId: $0) }
            )
        }

        func saveHistory(for bundleID: String) {
            cache.save(key: bundleID, context: .init(bundleID: bundleID, websiteURL: nil), inputSourceID: "ZH")
            cache.save(key: bundleID + "_website",
                       context: .init(bundleID: bundleID, websiteURL: URL(string: "https://example.com")),
                       inputSourceID: "EN")
        }
    }
}
