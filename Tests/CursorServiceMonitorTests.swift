import Foundation
import XCTest
@testable import Input_Source_Pro

final class CursorServiceMonitorTests: XCTestCase {
    private static let signalDenied = CursorServiceIssue(stage: .sendSignal, reason: .systemError, code: EPERM, pid: 101)

    func testControlChangeReplaysAnUnchangedDetectorFailureWithoutRestartingWorker() throws {
        let fixture = MonitorFixture()
        defer { fixture.monitor.stop() }
        let issue = CursorServiceIssue(stage: .checkResponsiveness, reason: .detectorUnavailable)
        fixture.setObservation(.unavailable(issue))
        fixture.monitor.setMode(.observe)
        try fixture.fire(after: 5, at: 5)
        try fixture.fire(after: 5, at: 10)
        try fixture.fire(after: 5, at: 15)
        _ = try fixture.waitForStatus(.needsAttention(issue))
        let count = fixture.snapshotCount
        fixture.monitor.setMode(.automatic)
        try fixture.waitForSnapshotCount(count + 1)
        XCTAssertEqual(fixture.latestSnapshot?.status, .needsAttention(issue))
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testDeadlineItselfBlocksSignalEvenBeforeTimeoutCallbackRuns() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let ticket = try XCTUnwrap(gate.begin(generation: generation, expiresAt: 10))
        XCTAssertEqual(gate.authorize(ticket, clock: { 10 }) {
            XCTFail("A delayed timer callback must not extend signal authorization")
            return .sent
        }, .cancelled)
        XCTAssertEqual(gate.finish(ticket), .init(authorization: nil))
    }

    func testObserveAndOffModesCannotCrossTheSignalGate() throws {
        let gate = CursorServiceOperationGate()
        let observing = gate.setMode(.observe)
        let ticket = try XCTUnwrap(gate.begin(generation: observing))
        var signals = 0
        XCTAssertEqual(gate.authorize(ticket) { signals += 1; return .sent }, .cancelled)
        XCTAssertEqual(gate.finish(ticket), .init(authorization: nil))
        let off = gate.setMode(.off)
        XCTAssertNil(gate.begin(generation: off))
        XCTAssertEqual(signals, 0)
    }

    func testDisablingInvalidatesAnAlreadyPreparedSignal() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let ticket = try XCTUnwrap(gate.begin(generation: generation))
        _ = gate.setMode(.off)
        XCTAssertEqual(gate.authorize(ticket) { XCTFail("Disabled request must not signal"); return .sent }, .cancelled)
        XCTAssertNil(gate.finish(ticket))
    }

    func testEverySuspensionMustClearBeforeAnotherOperationCanStart() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let ticket = try XCTUnwrap(gate.begin(generation: generation))
        _ = gate.setSuspended(true, reason: "sleep")
        _ = gate.setSuspended(true, reason: "session")
        let stillInactive = gate.setSuspended(false, reason: "sleep")
        XCTAssertTrue(stillInactive.suspended)
        XCTAssertNil(gate.begin(generation: stillInactive.generation))
        XCTAssertEqual(gate.authorize(ticket) { XCTFail("Sleeping request must not signal"); return .sent }, .cancelled)
        let active = gate.setSuspended(false, reason: "session")
        XCTAssertFalse(active.suspended)
        XCTAssertNotNil(gate.begin(generation: active.generation))
    }

    func testTimeoutInvalidatesLateAuthorizationAndOldCompletionCannotClearNewOperation() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let expired = try XCTUnwrap(gate.begin(generation: generation))
        XCTAssertEqual(gate.finish(expired), .init(authorization: nil))
        XCTAssertEqual(gate.authorize(expired) { XCTFail("Timed-out request must not signal"); return .sent }, .cancelled)
        let current = try XCTUnwrap(gate.begin(generation: generation))
        XCTAssertNil(gate.finish(expired))
        XCTAssertEqual(gate.authorize(current) { .sent }, .sent)
        XCTAssertEqual(gate.finish(current)?.authorization?.result, .sent)
    }

    func testSignalBoundaryIsAtMostOnceAndReportsWhetherSignalWasSent() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let ticket = try XCTUnwrap(gate.begin(generation: generation))
        var signals = 0
        XCTAssertEqual(gate.authorize(ticket) { signals += 1; return .sent }, .sent)
        XCTAssertEqual(gate.authorize(ticket) { signals += 1; return .sent }, .cancelled)
        XCTAssertEqual(signals, 1)
        XCTAssertEqual(gate.finish(ticket)?.authorization?.result, .sent)
        XCTAssertNil(gate.finish(ticket))
    }

    func testSignalFailureDoesNotClaimThatASignalWasSent() throws {
        let gate = CursorServiceOperationGate()
        let generation = gate.setMode(.automatic)
        let ticket = try XCTUnwrap(gate.begin(generation: generation))
        XCTAssertEqual(gate.authorize(ticket, clock: { 19 }) { .failed(Self.signalDenied) }, .failed(Self.signalDenied))
        let completion = try XCTUnwrap(gate.finish(ticket)?.authorization)
        XCTAssertEqual(completion.result, .failed(Self.signalDenied))
        XCTAssertEqual(completion.attemptedAt, 19)
    }

    func testMonitorOnlyConfirmsRecoveryAfterAHealthyReplacement() throws {
        let fixture = MonitorFixture()
        defer { fixture.monitor.stop() }
        try fixture.confirmHang()
        try fixture.waitForSignals(1)
        fixture.setObservation(.absent)
        try fixture.fire(after: 2, at: 21)
        try fixture.waitForStatus(.waitingForReplacement)
        try fixture.fire(after: 5, at: 26)
        let replacementPoll = try fixture.takeScheduled(after: 5)
        fixture.setObservation(.healthy(fixture.replacement))
        fixture.setNow(31)
        replacementPoll.perform()
        let recovered = try fixture.waitForStatus(.recovered)
        XCTAssertEqual(recovered.lastRecoveryAt, Date(timeIntervalSinceReferenceDate: 31))
        XCTAssertEqual(fixture.signalCount, 1)
        XCTAssertFalse(fixture.observedOnMainThread)
    }

    func testChangingToObserveCancelsPreparedTerminationAndClearsPendingPolicy() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Final check entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return authorize { fixture?.recordSignal(); return .sent }
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        fixture.setNow(20)
        fixture.monitor.setMode(.observe)
        _ = try fixture.waitForStatus(.monitoring)
        // The mode change settles policy before the native worker returns.
        // Consume its scheduled poll, then wait for the late completion to
        // reschedule. Advancing the clock earlier can legitimately observe a
        // still-occupied worker instead of starting the next healthy test step.
        _ = try fixture.takeScheduled(after: 5)
        release.signal()
        let settledPoll = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.signalCount, 0)
        fixture.setNow(25)
        settledPoll.perform()
        try fixture.fire(after: 2, at: 27)
        try fixture.fire(after: 2, at: 29)
        _ = try fixture.waitForStatus(.wouldRecover)
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testSleepCancelsPreparedTerminationAndWakeCanConfirmAFreshHang() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Final check entered")
        let returned = expectation(description: "Final check returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            let result = authorize { fixture?.recordSignal(); return .sent }
            returned.fulfill()
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        fixture.setNow(20)
        fixture.monitor.setSuspended(true, reason: "sleep")
        _ = try fixture.waitForStatus(.suspended)
        fixture.setTermination(nil)
        release.signal()
        wait(for: [returned], timeout: 3)
        fixture.setNow(100)
        fixture.monitor.setSuspended(false, reason: "sleep")
        try fixture.fire(after: 5, at: 105)
        try fixture.fire(after: 5, at: 110)
        try fixture.fire(after: 5, at: 115)
        try fixture.fire(after: 2, at: 117)
        try fixture.fire(after: 2, at: 119)
        try fixture.waitForSignals(1)
    }

    func testModeChangeSettlesPendingPolicyEvenWhileFinalCheckRemainsBlocked() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Final check entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return authorize { fixture?.recordSignal(); return .sent }
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        fixture.setNow(20)
        fixture.monitor.setMode(.observe)
        _ = try fixture.waitForStatus(.monitoring)
        try fixture.fire(after: 5, at: 25)
        _ = try fixture.waitForStatusMatching { if case .unavailable = $0 { return true }; return false }
        try fixture.fire(after: 5, at: 30)
        _ = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.signalCount, 0)
        XCTAssertEqual(fixture.observationCount, 5, "The blocked native worker must not be replaced with another worker")
    }

    func testSignalThatCrossedBoundaryBeforeSleepStillGetsRecoveryTracking() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Signal already sent")
        let returned = expectation(description: "Termination returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            let result = authorize { fixture?.recordSignal(); return .sent }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            returned.fulfill()
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        fixture.setNow(20)
        fixture.monitor.setSuspended(true, reason: "sleep")
        _ = try fixture.waitForStatus(.suspended)
        release.signal()
        wait(for: [returned], timeout: 3)
        fixture.setObservation(.healthy(fixture.replacement))
        fixture.setNow(100)
        fixture.monitor.setSuspended(false, reason: "sleep")
        try fixture.fire(after: 5, at: 105)
        try fixture.fire(after: 5, at: 110)
        try fixture.fire(after: 5, at: 115)
        _ = try fixture.waitForStatus(.recovered)
        XCTAssertEqual(fixture.signalCount, 1)
    }

    func testCompletedSignalFailureIsNotLostWhenModeChangesBeforeWorkerReturns() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Signal failed before callback")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { _, authorize in
            let result = authorize { .failed(Self.signalDenied) }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        fixture.setNow(20)
        fixture.monitor.setMode(.observe)
        _ = try fixture.waitForStatus(.needsAttention(Self.signalDenied))
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testTimedOutProbeDoesNotAccumulateWorkersOrAcceptItsLateResult() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Probe entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        let original = fixture.original
        fixture.setObserve {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return .unresponsive(original)
        }
        fixture.monitor.setMode(.automatic)
        try fixture.fire(after: 5, at: 15)
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 16)
        _ = try fixture.waitForStatusMatching { if case .unavailable = $0 { return true }; return false }
        try fixture.fire(after: 5, at: 21)
        try fixture.fire(after: 5, at: 26)
        _ = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.observationCount, 1)
        XCTAssertEqual(fixture.signalCount, 0)
        fixture.setNow(27)
        fixture.monitor.stop()
        _ = try fixture.waitForStatus(.off)
        release.signal()
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testTimedOutFinalCheckCannotSendALateSignal() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Final check entered")
        let returned = expectation(description: "Final check returned")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            let result = authorize { fixture?.recordSignal(); return .sent }
            returned.fulfill()
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 20)
        _ = try fixture.waitForStatusMatching { if case .retryScheduled = $0 { return true }; return false }
        release.signal()
        wait(for: [returned], timeout: 3)
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testTimedOutFinalCheckRetriesAfterWorkerReturnsWithoutModeToggle() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Final check entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return authorize { fixture?.recordSignal(); return .sent }
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 20)
        let retry = try fixture.waitForStatusMatching { if case .retryScheduled = $0 { return true }; return false }
        XCTAssertEqual(retry.nextRetryAt, Date(timeIntervalSinceReferenceDate: 25))
        _ = try fixture.takeScheduled(after: 5)
        fixture.setTermination(nil)
        release.signal()
        // Return of the timed-out worker keeps the existing retry deadline.
        try fixture.fire(after: 5, at: 25)
        XCTAssertEqual(fixture.signalCount, 0)
        try fixture.fire(after: 2, at: 27)
        XCTAssertEqual(fixture.signalCount, 0)
        try fixture.fire(after: 2, at: 29)
        try fixture.waitForSignals(1)
        _ = try fixture.waitForStatus(.waitingForExit)
        XCTAssertEqual(fixture.signalCount, 1)
    }

    func testTimeoutPreservesActualSignalErrorBeforeLateCallback() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Signal syscall failed")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { _, authorize in
            let result = authorize { .failed(Self.signalDenied) }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 20)
        _ = try fixture.waitForStatus(.needsAttention(Self.signalDenied))
        _ = try fixture.takeScheduled(after: 5)
        let countBeforeReturn = fixture.snapshotCount
        release.signal()
        _ = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.snapshotCount, countBeforeReturn, "A late callback must not overwrite the syscall error")
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testSignalBeforeTimeoutIsSettledOnceAndUsesItsActualTime() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Signal sent")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        fixture.setTermination { [weak fixture] _, authorize in
            let result = authorize { fixture?.recordSignal(); return .sent }
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return result
        }
        try fixture.confirmHang()
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 20)
        _ = try fixture.waitForStatus(.waitingForExit)
        _ = try fixture.takeScheduled(after: 2)
        fixture.setObservation(.healthy(fixture.replacement))
        fixture.setTermination(nil)
        release.signal()
        try fixture.fire(after: 2, at: 22)
        let recovered = try fixture.waitForStatus(.recovered)
        XCTAssertEqual(recovered.lastRecoveryAt, Date(timeIntervalSinceReferenceDate: 22))
        fixture.setObservation(.unresponsive(fixture.replacement))
        try fixture.fire(after: 5, at: 27)
        let cooldown = try fixture.waitForStatus(.cooldown(until: 79))
        XCTAssertEqual(cooldown.nextRetryAt, Date(timeIntervalSinceReferenceDate: 79))
        XCTAssertEqual(cooldown.lastRecoveryAt, recovered.lastRecoveryAt)
        XCTAssertEqual(fixture.signalCount, 1)
    }

    func testInvalidationQueuedBehindReturnedCallbackPreservesSentSignal() throws {
        let fixture = try callbackInvalidationRace(result: .sent)
        defer { fixture.monitor.stop() }
        fixture.setObservation(.healthy(fixture.replacement))

        try fixture.fire(after: 2, at: 21.5)
        _ = try fixture.waitForStatus(.recovered)

        XCTAssertEqual(fixture.signalCount, 1)
    }

    func testInvalidationQueuedBehindReturnedCallbackPreservesSignalFailure() throws {
        let fixture = try callbackInvalidationRace(result: .failed(Self.signalDenied))
        defer { fixture.monitor.stop() }

        _ = try fixture.waitForStatus(.needsAttention(Self.signalDenied))

        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testInvalidationQueuedBehindReturnedCallbackCancelsUnsentPendingRequest() throws {
        let fixture = try callbackInvalidationRace(result: .cancelled)
        defer { fixture.monitor.stop() }

        _ = try fixture.waitForStatus(.monitoring)

        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testBusyWorkerDoesNotReplaceASettledSignalOutcomeWithPreparationTimeout() throws {
        for outcome in [CursorServiceTerminationResult.sent, .failed(Self.signalDenied)] {
            let fixture = MonitorFixture()
            let entered = expectation(description: "Signal outcome recorded")
            let release = DispatchSemaphore(value: 0)
            defer { release.signal(); fixture.monitor.stop() }
            fixture.setTermination { [weak fixture] _, authorize in
                let result = authorize {
                    if outcome == .sent { fixture?.recordSignal() }
                    return outcome
                }
                entered.fulfill()
                _ = release.wait(timeout: .now() + 3)
                return result
            }
            try fixture.confirmHang()
            wait(for: [entered], timeout: 3)
            try fixture.fire(after: 1, at: 20)
            let pollDelay: TimeInterval = outcome == .sent ? 2 : 5
            try fixture.fire(after: pollDelay, at: 20 + pollDelay)
            _ = try fixture.takeScheduled(after: 5)

            let misleading = CursorServiceIssue(stage: .prepareRecovery, reason: .deadlineExceeded, pid: 101)
            XCTAssertNotEqual(fixture.latestSnapshot?.status, .unavailable(misleading),
                              "The syscall result is already known; a slow callback is not a failed preparation")
        }
    }

    func testWorkerReleaseRejectsAnAlreadyQueuedPollThatWasRescheduled() throws {
        let fixture = MonitorFixture()
        let workerEntered = expectation(description: "Final check is blocked")
        let callbackEntered = expectation(description: "Timed-out callback is on the control queue")
        let prematureProbe = expectation(description: "A superseded poll must not start a probe")
        prematureProbe.isInverted = true
        let returnWorker = DispatchSemaphore(value: 0)
        let returnCallback = DispatchSemaphore(value: 0)
        let onceLock = NSLock()
        var didBlock = false
        defer {
            returnWorker.signal()
            returnCallback.signal()
            fixture.setNowOverride(nil)
            fixture.monitor.stop()
        }
        fixture.setTermination { _, _ in
            workerEntered.fulfill()
            _ = returnWorker.wait(timeout: .now() + 3)
            return .cancelled
        }
        try fixture.confirmHang()
        wait(for: [workerEntered], timeout: 3)
        try fixture.fire(after: 1, at: 20)
        let supersededPoll = try fixture.takeScheduled(after: 5)
        let original = fixture.original
        fixture.setObserve {
            prematureProbe.fulfill()
            return .healthy(original)
        }
        fixture.setNowOverride {
            onceLock.lock()
            let shouldBlock = !didBlock
            didBlock = true
            onceLock.unlock()
            if shouldBlock {
                callbackEntered.fulfill()
                _ = returnCallback.wait(timeout: .now() + 3)
            }
            return 20
        }
        returnWorker.signal()
        wait(for: [callbackEntered], timeout: 3)
        // The outer work item has already enqueued its tick. Cancelling that
        // item during releaseWorker cannot remove the queued inner closure.
        supersededPoll.perform()
        returnCallback.signal()
        let currentPoll = try fixture.takeScheduled(after: 5)
        fixture.setNowOverride(nil)
        wait(for: [prematureProbe], timeout: 0.2)
        XCTAssertEqual(fixture.observationCount, 5)

        fixture.setObserve(nil)
        fixture.setObservation(.healthy(original))
        fixture.setNow(25)
        currentPoll.perform()
        _ = try fixture.waitForStatus(.healthy)
        XCTAssertEqual(fixture.observationCount, 6)
        XCTAssertEqual(fixture.signalCount, 0)
    }

    func testLongBlockedWorkerIsReportedWithoutStartingAnotherWorker() throws {
        let fixture = MonitorFixture()
        let entered = expectation(description: "Native query entered")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.monitor.stop() }
        let original = fixture.original
        fixture.setObserve {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 3)
            return .unresponsive(original)
        }
        fixture.monitor.setMode(.automatic)
        try fixture.fire(after: 5, at: 15)
        wait(for: [entered], timeout: 3)
        try fixture.fire(after: 1, at: 16)
        for now in [21.0, 26, 31, 36, 41, 46] { try fixture.fire(after: 5, at: now) }
        _ = try fixture.waitForStatus(.workerBlocked)
        XCTAssertEqual(fixture.observationCount, 1)
        XCTAssertEqual(fixture.signalCount, 0)
        _ = try fixture.takeScheduled(after: 5)
        fixture.setObserve(nil)
        fixture.setObservation(.healthy(original))
        release.signal()
        try fixture.fire(after: 5, at: 51)
        _ = try fixture.waitForStatus(.healthy)
        XCTAssertEqual(fixture.observationCount, 2)
    }

    func testBlockedUIDeliveryRetainsOnlyLatestSnapshot() throws {
        let fixture = MonitorFixture(holdDelivery: true)
        defer { fixture.monitor.stop() }
        fixture.setObservation(.healthy(fixture.original))
        fixture.monitor.setMode(.observe)
        try fixture.fire(after: 5, at: 5)
        try fixture.fire(after: 5, at: 10)
        try fixture.fire(after: 5, at: 15)
        // Scheduling the next poll happens after publication on the control queue.
        let nextPoll = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.pendingDeliveries, 1)
        XCTAssertEqual(fixture.snapshotCount, 0)
        fixture.flushDelivery()
        _ = try fixture.waitForStatus(.healthy)
        XCTAssertEqual(fixture.snapshotCount, 1)
        fixture.setNow(20)
        nextPoll.perform()
        _ = try fixture.takeScheduled(after: 5)
        XCTAssertEqual(fixture.pendingDeliveries, 0, "Unchanged healthy polling should not enqueue another UI task")
        XCTAssertEqual(fixture.snapshotCount, 1)
    }

    private func callbackInvalidationRace(result expectedResult: CursorServiceTerminationResult) throws -> MonitorFixture {
        let fixture = MonitorFixture()
        let workerEntered = expectation(description: "Native operation has its result")
        let callbackEntered = expectation(description: "Control callback started before invalidation")
        let returnWorker = DispatchSemaphore(value: 0)
        let returnCallback = DispatchSemaphore(value: 0)
        let onceLock = NSLock()
        var didBlock = false
        defer { returnWorker.signal(); returnCallback.signal() }
        fixture.setTermination { [weak fixture] _, authorize in
            let result: CursorServiceTerminationResult
            if expectedResult == .cancelled {
                result = .cancelled
            } else {
                result = authorize {
                    if expectedResult == .sent { fixture?.recordSignal() }
                    return expectedResult
                }
            }
            workerEntered.fulfill()
            _ = returnWorker.wait(timeout: .now() + 3)
            return result
        }
        try fixture.confirmHang()
        wait(for: [workerEntered], timeout: 3)
        fixture.setNow(19.5)
        fixture.setNowOverride {
            onceLock.lock()
            let shouldBlock = !didBlock
            didBlock = true
            onceLock.unlock()
            if shouldBlock {
                callbackEntered.fulfill()
                _ = returnCallback.wait(timeout: .now() + 3)
            }
            return 19.5
        }
        returnWorker.signal()
        wait(for: [callbackEntered], timeout: 3)
        // setMode invalidates the gate synchronously. Its control callback is
        // queued behind the worker callback currently blocked inside now().
        fixture.monitor.setMode(.observe)
        returnCallback.signal()
        fixture.setNowOverride(nil)
        return fixture
    }
}

/// All process data, signal operations, clocks and timers are fixtures. The
/// monitor's own queues still run so cancellation and late callbacks are tested.
private final class MonitorFixture: @unchecked Sendable {
    typealias Termination = (CursorServiceIdentity, CursorServiceMonitor.AuthorizeSignal) -> CursorServiceTerminationResult

    struct Failure: Error {}
    private struct Scheduled {
        let delay: TimeInterval
        let item: DispatchWorkItem
    }

    let original = CursorServiceIdentity(pid: 101, uid: 501, startSeconds: 1,
                                         startMicroseconds: 10, executablePath: "/fixture/CursorUIViewService")
    let replacement = CursorServiceIdentity(pid: 102, uid: 501, startSeconds: 2,
                                            startMicroseconds: 20, executablePath: "/fixture/CursorUIViewService")
    private let condition = NSCondition()
    private var clock: TimeInterval = 0
    private var nowOverride: (() -> TimeInterval)?
    private var observation: CursorServiceObservation = .absent
    private var observeOverride: (() -> CursorServiceObservation)?
    private var terminationOverride: Termination?
    private var scheduled: [Scheduled] = []
    private var deliveries: [() -> Void] = []
    private var snapshots: [CursorServiceMonitorSnapshot] = []
    private var observations = 0
    private var signals = 0
    private var mainThreadObservation = false
    private let holdDelivery: Bool
    private(set) var monitor: CursorServiceMonitor!

    init(holdDelivery: Bool = false) {
        self.holdDelivery = holdDelivery
        observation = .unresponsive(original)
        monitor = CursorServiceMonitor(
            dependencies: .init(
                observe: { [weak self] in self?.observe() ?? .unavailable(CursorServiceIssue(stage: .observeService, reason: .unexpectedFailure)) },
                terminate: { [weak self] identity, authorize in self?.terminate(identity, authorize: authorize) ?? .cancelled },
                now: { [weak self] in self?.readNow() ?? 0 },
                date: { [weak self] in Date(timeIntervalSinceReferenceDate: self?.withLock { self?.clock ?? 0 } ?? 0) },
                qos: .userInteractive
            ),
            scheduleAfter: { [weak self] delay, item in self?.withLock { self?.scheduled.append(.init(delay: delay, item: item)) } },
            deliver: { [weak self] work in
                guard let self else { return }
                if self.holdDelivery { self.withLock { self.deliveries.append(work) } } else { work() }
            },
            onUpdate: { [weak self] snapshot in self?.withLock { self?.snapshots.append(snapshot) } }
        )
    }

    var signalCount: Int { withLock { signals } }
    var observationCount: Int { withLock { observations } }
    var snapshotCount: Int { withLock { snapshots.count } }
    var latestSnapshot: CursorServiceMonitorSnapshot? { withLock { snapshots.last } }
    var pendingDeliveries: Int { withLock { deliveries.count } }
    var observedOnMainThread: Bool { withLock { mainThreadObservation } }

    func setNow(_ value: TimeInterval) { withLock { clock = value } }
    func setNowOverride(_ value: (() -> TimeInterval)?) { withLock { nowOverride = value } }
    func setObservation(_ value: CursorServiceObservation) { withLock { observation = value } }
    func setObserve(_ value: (() -> CursorServiceObservation)?) { withLock { observeOverride = value } }
    func setTermination(_ value: Termination?) { withLock { terminationOverride = value } }
    func recordSignal() { withLock { signals += 1 } }

    private func readNow() -> TimeInterval {
        let (override, value) = withLock { (nowOverride, clock) }
        return override?() ?? value
    }

    func confirmHang() throws {
        monitor.setMode(.automatic)
        try fire(after: 5, at: 5)
        try fire(after: 5, at: 10)
        try fire(after: 5, at: 15)
        try fire(after: 2, at: 17)
        try fire(after: 2, at: 19)
    }

    func fire(after delay: TimeInterval, at now: TimeInterval) throws {
        let item = try takeScheduled(after: delay)
        setNow(now)
        item.perform()
    }

    func takeScheduled(after delay: TimeInterval) throws -> DispatchWorkItem {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while true {
            scheduled.removeAll { $0.item.isCancelled }
            if let index = scheduled.firstIndex(where: { abs($0.delay - delay) < 0.001 }) {
                return scheduled.remove(at: index).item
            }
            guard condition.wait(until: deadline) else { throw Failure() }
        }
    }

    @discardableResult
    func waitForStatus(_ status: CursorServiceRecoveryPolicy.Status) throws -> CursorServiceMonitorSnapshot {
        try waitForStatusMatching { $0 == status }
    }

    @discardableResult
    func waitForStatusMatching(_ matches: (CursorServiceRecoveryPolicy.Status) -> Bool) throws -> CursorServiceMonitorSnapshot {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while true {
            if let snapshot = snapshots.last(where: { matches($0.status) }) { return snapshot }
            guard condition.wait(until: deadline) else { throw Failure() }
        }
    }

    func waitForSnapshotCount(_ count: Int) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while snapshots.count < count {
            guard condition.wait(until: deadline) else { throw Failure() }
        }
    }

    func waitForSignals(_ count: Int) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(3)
        while signals < count {
            guard condition.wait(until: deadline) else { throw Failure() }
        }
    }

    func flushDelivery() {
        let work = withLock { () -> [() -> Void] in
            let queued = deliveries
            deliveries.removeAll()
            return queued
        }
        work.forEach { $0() }
    }

    private func observe() -> CursorServiceObservation {
        let (override, value) = withLock { () -> ((() -> CursorServiceObservation)?, CursorServiceObservation) in
            observations += 1
            mainThreadObservation = mainThreadObservation || Thread.isMainThread
            return (observeOverride, observation)
        }
        return override?() ?? value
    }

    private func terminate(_ identity: CursorServiceIdentity,
                           authorize: CursorServiceMonitor.AuthorizeSignal) -> CursorServiceTerminationResult {
        if let override = withLock({ terminationOverride }) { return override(identity, authorize) }
        return authorize { recordSignal(); return .sent }
    }

    @discardableResult
    private func withLock<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.broadcast(); condition.unlock() }
        return body()
    }
}
