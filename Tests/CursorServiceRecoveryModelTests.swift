import XCTest
import Darwin
@testable import Input_Source_Pro

@MainActor
final class CursorServiceRecoveryModelTests: XCTestCase {
    private final class Monitor: CursorServiceMonitoring, @unchecked Sendable {
        var modes: [CursorServiceRecoveryPolicy.Mode] = []
        var stopped = false
        var onUpdate: ((CursorServiceMonitorSnapshot) -> Void)?
        func setMode(_ mode: CursorServiceRecoveryPolicy.Mode) { modes.append(mode) }
        func setSuspended(_: Bool, reason _: String) {}
        func stop() { stopped = true }
    }

    func testFreshInstallStartsOffAndUsesOnlyInjectedRuntime() throws {
        let suite = "CursorServiceRecoveryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let runtime = Monitor()
        let model = CursorServiceRecoveryModel(defaults: defaults, observeSession: false, makeMonitor: { _ in runtime })
        XCTAssertEqual(model.mode, .off)
        XCTAssertEqual(runtime.modes, [.off])
        XCTAssertNil(defaults.object(forKey: CursorServiceRecoveryModel.modeKey))
    }

    func testModePersistsLocallyAndRepeatedSelectionDoesNotResetRecovery() throws {
        let suite = "CursorServiceRecoveryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("observe", forKey: CursorServiceRecoveryModel.modeKey)
        let runtime = Monitor()
        let model = CursorServiceRecoveryModel(defaults: defaults, observeSession: false, makeMonitor: { _ in runtime })
        XCTAssertEqual(model.mode, .observe)
        model.setMode(.automatic)
        model.setMode(.automatic)
        XCTAssertEqual(runtime.modes, [.observe, .automatic])
        XCTAssertEqual(defaults.string(forKey: CursorServiceRecoveryModel.modeKey), "automatic")
        model.setMode(.off)
        model.stop()
        XCTAssertTrue(runtime.stopped)
        XCTAssertEqual(defaults.string(forKey: CursorServiceRecoveryModel.modeKey), "off")
    }

    func testUnknownSavedModeFailsClosed() throws {
        let suite = "CursorServiceRecoveryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("future-mode", forKey: CursorServiceRecoveryModel.modeKey)
        let runtime = Monitor()
        let model = CursorServiceRecoveryModel(defaults: defaults, observeSession: false, makeMonitor: { _ in runtime })
        XCTAssertEqual(model.mode, .off)
        XCTAssertEqual(runtime.modes, [.off])
    }

    func testTemporaryFailureDisplaysItsReasonAndScheduledCheck() throws {
        try withModel { model, runtime in
            let date = Date(timeIntervalSinceReferenceDate: 123)
            let issue = CursorServiceIssue(stage: .inspectProcess, reason: .systemError, code: EPERM, pid: 42)
            runtime.onUpdate?(.init(status: .retryScheduled(issue: issue, notBefore: 123),
                                    lastRecoveryAt: nil, nextRetryAt: date))

            XCTAssertEqual(model.statusText, "Cursor Recovery Status Retry Scheduled".i18n())
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Identity Unavailable".i18n())
            XCTAssertEqual(model.nextRetryAt, date)
            XCTAssertNil(model.lastRecoveryAt)
        }
    }

    func testSignalDenialAndMissingDetectorHaveDifferentExplanations() throws {
        try withModel { model, runtime in
            let denied = CursorServiceIssue(stage: .sendSignal, reason: .systemError, code: EPERM, pid: 42)
            runtime.onUpdate?(.init(status: .needsAttention(denied), lastRecoveryAt: nil))
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Signal Denied".i18n())
            XCTAssertNil(model.nextRetryAt)

            let unsupported = CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable)
            runtime.onUpdate?(.init(status: .needsAttention(unsupported), lastRecoveryAt: nil))
            XCTAssertEqual(model.statusText, "Cursor Recovery Status Needs Attention".i18n())
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Detector Unavailable".i18n())
            XCTAssertNil(model.nextRetryAt)
        }
    }

    func testHealthyAndOffClearRetryDetailsButKeepConfirmedRecoveryTime() throws {
        try withModel { model, runtime in
            let recoveredAt = Date(timeIntervalSinceReferenceDate: 100)
            let retryAt = Date(timeIntervalSinceReferenceDate: 200)
            runtime.onUpdate?(.init(status: .recovered, lastRecoveryAt: recoveredAt))
            runtime.onUpdate?(.init(status: .rateLimited(until: 200),
                                    lastRecoveryAt: recoveredAt, nextRetryAt: retryAt))
            XCTAssertEqual(model.detailText, "Cursor Recovery Detail Rate Limited".i18n())
            XCTAssertEqual(model.nextRetryAt, retryAt)

            runtime.onUpdate?(.init(status: .healthy, lastRecoveryAt: recoveredAt))
            XCTAssertNil(model.detailText)
            XCTAssertNil(model.nextRetryAt)
            XCTAssertEqual(model.lastRecoveryAt, recoveredAt)

            runtime.onUpdate?(.init(status: .rateLimited(until: 200),
                                    lastRecoveryAt: recoveredAt, nextRetryAt: retryAt))
            model.setMode(.off)
            XCTAssertEqual(model.statusText, "Cursor Recovery Status Off".i18n())
            XCTAssertNil(model.detailText)
            XCTAssertNil(model.nextRetryAt)
            XCTAssertEqual(model.lastRecoveryAt, recoveredAt)
        }
    }

    func testOldProcessAndBlockedWorkerHaveDistinctGuidance() throws {
        try withModel { model, runtime in
            runtime.onUpdate?(.init(status: .originalDidNotExit, lastRecoveryAt: nil))
            XCTAssertEqual(model.statusText, "Cursor Recovery Status Original Did Not Exit".i18n())
            XCTAssertEqual(model.detailText, "Cursor Recovery Detail Original Did Not Exit".i18n())

            runtime.onUpdate?(.init(status: .workerBlocked, lastRecoveryAt: nil))
            XCTAssertEqual(model.statusText, "Cursor Recovery Status Worker Blocked".i18n())
            XCTAssertEqual(model.detailText, "Cursor Recovery Detail Worker Blocked".i18n())
            XCTAssertNil(model.nextRetryAt)
        }
    }

    func testObservationAndPreparationTimeoutsKeepTheirOwnStage() throws {
        try withModel { model, runtime in
            let observation = CursorServiceIssue(stage: .observeService, reason: .deadlineExceeded)
            runtime.onUpdate?(.init(status: .unavailable(observation), lastRecoveryAt: nil))
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Observation Timed Out".i18n())

            let preparation = CursorServiceIssue(stage: .prepareRecovery, reason: .deadlineExceeded)
            runtime.onUpdate?(.init(status: .retryScheduled(issue: preparation, notBefore: 100),
                                    lastRecoveryAt: nil, nextRetryAt: Date(timeIntervalSinceReferenceDate: 100)))
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Preparation Timed Out".i18n())
        }
    }

    func testPendingOperationShowsNeutralWaitingExplanation() throws {
        try withModel { model, runtime in
            let pending = CursorServiceIssue(stage: .prepareRecovery, reason: .operationPending)
            runtime.onUpdate?(.init(status: .unavailable(pending), lastRecoveryAt: nil))
            XCTAssertEqual(model.detailText, "Cursor Recovery Issue Operation Pending".i18n())
            XCTAssertNotEqual(model.detailText, "Cursor Recovery Issue Preparation Timed Out".i18n())
            XCTAssertNil(model.nextRetryAt)
        }
    }

    func testRecoveryDiagnosticsAreIncludedInEveryBundledLanguage() throws {
        let keys = [
            "Cursor Service Recovery Next Check",
            "Cursor Recovery Status Retry Scheduled", "Cursor Recovery Status Rate Limited",
            "Cursor Recovery Status Needs Attention", "Cursor Recovery Status Original Did Not Exit",
            "Cursor Recovery Status Worker Blocked", "Cursor Recovery Detail Original Did Not Exit",
            "Cursor Recovery Detail Worker Blocked", "Cursor Recovery Detail Rate Limited",
            "Cursor Recovery Issue Process Changed", "Cursor Recovery Issue Invalid Response",
            "Cursor Recovery Issue Ambiguous Targets", "Cursor Recovery Issue Detector Unavailable",
            "Cursor Recovery Issue Process Not Registered", "Cursor Recovery Issue Connection Unavailable",
            "Cursor Recovery Issue Operation Pending",
            "Cursor Recovery Issue Deadline Exceeded", "Cursor Recovery Issue Invalid User Context",
            "Cursor Recovery Issue Observation Timed Out", "Cursor Recovery Issue Preparation Timed Out",
            "Cursor Recovery Issue Observation Unavailable", "Cursor Recovery Issue Preparation Failed",
            "Cursor Recovery Issue Enumeration Failed", "Cursor Recovery Issue Identity Unavailable",
            "Cursor Recovery Issue Responsiveness Unavailable", "Cursor Recovery Issue Signal Denied",
            "Cursor Recovery Issue Signal Failed",
        ]
        for language in ["en", "zh-Hans", "zh-Hant", "ja", "ko"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in keys {
                let text = bundle.localizedString(forKey: key, value: "missing", table: "Localizable")
                XCTAssertNotEqual(text, "missing", "Missing \(language) text for \(key)")
                XCTAssertFalse(text.isEmpty, "Empty \(language) text for \(key)")
            }
        }
    }

    private func withModel(_ body: (CursorServiceRecoveryModel, Monitor) -> Void) throws {
        let suite = "CursorServiceRecoveryModelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("automatic", forKey: CursorServiceRecoveryModel.modeKey)
        let runtime = Monitor()
        let model = CursorServiceRecoveryModel(defaults: defaults, observeSession: false, makeMonitor: { update in
            runtime.onUpdate = update
            return runtime
        })
        body(model, runtime)
    }
}
