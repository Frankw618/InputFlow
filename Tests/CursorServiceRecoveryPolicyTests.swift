import XCTest
@testable import Input_Source_Pro

final class CursorServiceRecoveryPolicyTests: XCTestCase {
    private typealias Policy = CursorServiceRecoveryPolicy
    private typealias Identity = CursorServiceIdentity
    private typealias Issue = CursorServiceIssue

    private let original = Identity(pid: 101, uid: 501, startSeconds: 1,
                                    startMicroseconds: 10, executablePath: "/fixture/CursorUIViewService")
    private let replacement = Identity(pid: 102, uid: 501, startSeconds: 2,
                                       startMicroseconds: 20, executablePath: "/fixture/CursorUIViewService")
    private let transient = Issue(stage: .prepareRecovery, reason: .deadlineExceeded)
    private let denied = Issue(stage: .sendSignal, reason: .systemError, code: 1, pid: 101)
    private let unknown = Issue(stage: .checkResponsiveness, reason: .connectionUnavailable)

    func testRegressionFailedRecoveryKeepsObservingWithoutOffOn() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        let failed = policy.recordTerminationResult(for: original, result: .deferred(transient), now: 19)
        XCTAssertNotNil(failed.nextDelay, "A failed recovery must not stop observations indefinitely")
        XCTAssertEqual(failed.status, .retryScheduled(issue: transient, notBefore: 24))
        XCTAssertEqual(policy.consume(.healthy(original), now: 24).status, .healthy)
    }

    func testRegressionExhaustedBudgetKeepsObserving() {
        var policy = exhaustedPolicy()
        let exhausted = qualify(&policy, identity: identity(4), beginning: 210)
        XCTAssertNil(exhausted.terminate)
        XCTAssertNotNil(exhausted.nextDelay, "An exhausted rolling budget must remain observable")
        XCTAssertEqual(exhausted.status, .rateLimited(until: 619))
    }

    func testRegressionOriginalExitTimeoutKeepsObserving() {
        var policy = recoveringPolicy()
        let expired = policy.consume(.unresponsive(original), now: 49)
        XCTAssertNil(expired.terminate)
        XCTAssertNotNil(expired.nextDelay, "A slow original exit must not disable future verification")
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 54).status, .recovered)
    }

    func testOffNeverSchedulesOrTerminates() {
        var policy = Policy(now: 0)
        for now in [0.0, 15, 20, 1_000] {
            let decision = policy.consume(.unresponsive(original), now: now)
            XCTAssertEqual(decision.status, .off)
            XCTAssertNil(decision.nextDelay)
            XCTAssertNil(decision.terminate)
        }
    }

    func testStartupGraceDiscardsEarlyFailuresAndKeepsNormalPollingBounded() {
        var policy = Policy(mode: .automatic, now: 0)
        for now in [0.0, 5, 10, 14.5] {
            let decision = policy.consume(.unresponsive(original), now: now)
            XCTAssertEqual(decision.status, .warmingUp)
            XCTAssertNil(decision.terminate)
            XCTAssertEqual(decision.nextDelay, min(5, 15 - now))
        }
        let first = policy.consume(.unresponsive(original), now: 15)
        XCTAssertEqual(first.status, .suspected(count: 1))
        XCTAssertEqual(first.nextDelay, 2)
        XCTAssertEqual(policy.consume(.healthy(original), now: 17).nextDelay, 5)
    }

    func testRequiresThreeObservationsAndAtLeastFourSeconds() {
        var policy = Policy(mode: .automatic, now: 0)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 15).terminate)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 15.1).terminate)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 15.2).terminate)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 18.999).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 19).terminate, original)

        var sparse = Policy(mode: .automatic, now: 0)
        XCTAssertNil(sparse.consume(.unresponsive(original), now: 15).terminate)
        XCTAssertNil(sparse.consume(.unresponsive(original), now: 20).terminate)
        XCTAssertEqual(sparse.consume(.unresponsive(original), now: 22).terminate, original)
    }

    func testPendingSignalIsRequestedOnlyOnce() {
        var policy = Policy(mode: .automatic, now: 0)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 15).terminate, original)
        for now in [20.0, 21, 30] {
            let pending = policy.consume(.unresponsive(original), now: now)
            XCTAssertEqual(pending.status, .waitingForExit)
            XCTAssertNil(pending.terminate)
        }
    }

    func testObserveModeNeverSignalsAndCannotDonateConfirmationToAutomaticMode() {
        var policy = Policy(mode: .observe, now: 0)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 15).status, .wouldRecover)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 300).terminate)
        _ = policy.setMode(.automatic, now: 301)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 301).status, .suspected(count: 1))
        XCTAssertNil(policy.consume(.unresponsive(original), now: 303).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 305).terminate, original)
    }

    func testHealthyAbsentAndUnknownEachBreakTheConfirmationSequence() {
        for interruption in [CursorServiceObservation.healthy(original), .absent, .unavailable(unknown)] {
            var policy = Policy(mode: .automatic, now: 0)
            _ = policy.consume(.unresponsive(original), now: 15)
            _ = policy.consume(.unresponsive(original), now: 17)
            XCTAssertNil(policy.consume(interruption, now: 18).terminate)
            XCTAssertEqual(policy.consume(.unresponsive(original), now: 19).status, .suspected(count: 1))
            XCTAssertNil(policy.consume(.unresponsive(original), now: 21).terminate)
            XCTAssertEqual(policy.consume(.unresponsive(original), now: 23).terminate, original)
        }
    }

    func testEveryIdentityFieldParticipatesInConfirmation() {
        let changedIdentities = [
            replacement,
            Identity(pid: original.pid, uid: 502, startSeconds: 1,
                     startMicroseconds: 10, executablePath: original.executablePath),
            Identity(pid: original.pid, uid: 501, startSeconds: 2,
                     startMicroseconds: 10, executablePath: original.executablePath),
            Identity(pid: original.pid, uid: 501, startSeconds: 1,
                     startMicroseconds: 11, executablePath: original.executablePath),
            Identity(pid: original.pid, uid: 501, startSeconds: 1,
                     startMicroseconds: 10, executablePath: "/fixture/other")
        ]
        for identity in changedIdentities {
            var policy = Policy(mode: .automatic, now: 0)
            _ = policy.consume(.unresponsive(original), now: 15)
            _ = policy.consume(.unresponsive(original), now: 17)
            let changed = policy.consume(.unresponsive(identity), now: 19)
            XCTAssertEqual(changed.status, .suspected(count: 1))
            XCTAssertNil(changed.terminate)
        }
    }

    func testCancelledFinalChecksSpendNoSignalBudgetOrCooldown() {
        var policy = Policy(mode: .automatic, now: 0)
        for index in 0..<5 {
            let start = 15.0 + Double(index) * 5
            XCTAssertEqual(qualify(&policy, identity: original, beginning: start).terminate, original)
            XCTAssertEqual(policy.recordTerminationResult(for: original, result: .cancelled, now: start + 4).status,
                           .monitoring)
        }
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 40).terminate, original)
    }

    func testResultForDifferentIdentityCannotCompletePendingSignal() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        XCTAssertEqual(policy.recordTerminationResult(for: replacement, result: .deferred(transient), now: 19).status,
                       .waitingForExit)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .cancelled, now: 20).status, .monitoring)
    }

    func testTransientFailuresBackOffFiveFifteenSixtyAndRemainCapped() {
        var policy = Policy(mode: .automatic, now: 0)
        var beginning = 15.0
        for delay in [5.0, 15, 60, 60, 60] {
            XCTAssertEqual(qualify(&policy, identity: original, beginning: beginning).terminate, original)
            let failedAt = beginning + 4
            let until = failedAt + delay
            let failed = policy.recordTerminationResult(for: original, result: .deferred(transient), now: failedAt)
            XCTAssertEqual(failed.status, .retryScheduled(issue: transient, notBefore: until))
            XCTAssertEqual(failed.nextDelay, min(5, delay))
            for now in [failedAt + 1, until - 0.001] {
                let waiting = policy.consume(.unresponsive(original), now: now)
                XCTAssertNil(waiting.terminate)
                XCTAssertEqual(waiting.status, .retryScheduled(issue: transient, notBefore: until))
            }
            XCTAssertEqual(policy.consume(.unresponsive(original), now: until).status, .suspected(count: 1))
            // Cancel the first observation before beginning the next explicit
            // three-sample sequence; it must not refill the retry failure count.
            _ = policy.consume(.absent, now: until)
            beginning = until
        }
    }

    func testTransientFailureReportedAsFailedStillRetriesSafely() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .failed(transient), now: 19).status,
                       .retryScheduled(issue: transient, notBefore: 24))
    }

    func testOffOnDoesNotResetPreflightBackoffOrFailureCount() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .deferred(transient), now: 19)
        _ = policy.setMode(.off, now: 20)
        _ = policy.setMode(.automatic, now: 21)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 36).terminate, original)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .deferred(transient), now: 40).status,
                       .retryScheduled(issue: transient, notBefore: 55))
        _ = policy.setMode(.off, now: 41)
        _ = policy.setMode(.automatic, now: 42)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 57).terminate, original)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .deferred(transient), now: 61).status,
                       .retryScheduled(issue: transient, notBefore: 121))
        _ = policy.setMode(.off, now: 62)
        _ = policy.setMode(.automatic, now: 63)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 78).status,
                       .retryScheduled(issue: transient, notBefore: 121))
    }

    func testThirtySecondsOfContinuousHealthySameInstanceResetsPreflightFailures() {
        var policy = retryingPolicy()
        for now in stride(from: 20.0, through: 50, by: 5) {
            XCTAssertEqual(policy.consume(.healthy(original), now: now).status, .healthy)
        }
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 51).terminate, original)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .deferred(transient), now: 55).status,
                       .retryScheduled(issue: transient, notBefore: 60))
    }

    func testHealthyResetRequiresContinuityAndAnUnchangedIdentity() {
        for interruption in [CursorServiceObservation.absent, .unavailable(unknown), .healthy(replacement),
                             .unresponsive(original)] {
            var policy = retryingPolicy()
            for now in [20.0, 25, 30, 35, 40] { _ = policy.consume(.healthy(original), now: now) }
            _ = policy.consume(interruption, now: 45)
            _ = policy.consume(.healthy(original), now: 50)
            XCTAssertEqual(qualify(&policy, identity: original, beginning: 51).terminate, original)
            XCTAssertEqual(policy.recordTerminationResult(for: original, result: .deferred(transient), now: 55).status,
                           .retryScheduled(issue: transient, notBefore: 70))
        }
        var delayed = retryingPolicy()
        _ = delayed.consume(.healthy(original), now: 20)
        _ = delayed.consume(.healthy(original), now: 100)
        XCTAssertEqual(qualify(&delayed, identity: original, beginning: 101).terminate, original)
        XCTAssertEqual(delayed.recordTerminationResult(for: original, result: .deferred(transient), now: 105).status,
                       .retryScheduled(issue: transient, notBefore: 120))
    }

    func testSuccessfulSignalResetsPreflightFailureCountWithoutClearingSignalBudget() {
        var policy = retryingPolicy()
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 24).terminate, original)
        _ = policy.recordTerminationResult(for: original, result: .sent, now: 28)
        _ = policy.consume(.healthy(replacement), now: 29)
        XCTAssertEqual(qualify(&policy, identity: replacement, beginning: 88).terminate, replacement)
        XCTAssertEqual(policy.recordTerminationResult(for: replacement, result: .deferred(transient), now: 92).status,
                       .retryScheduled(issue: transient, notBefore: 97))
    }

    func testSignalFailureRequiresExplicitRetryOrDifferentInstanceButKeepsObserving() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        let failed = policy.recordTerminationResult(for: original, result: .failed(denied), now: 19)
        XCTAssertEqual(failed.status, .needsAttention(denied))
        XCTAssertEqual(failed.nextDelay, 5)
        for now in stride(from: 20.0, through: 55, by: 5) {
            XCTAssertEqual(policy.consume(.healthy(original), now: now).status, .healthy)
        }
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 60).status, .needsAttention(denied))
        _ = policy.setMode(.observe, now: 61)
        _ = policy.setMode(.automatic, now: 62)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 63).status, .needsAttention(denied))
        _ = policy.setMode(.off, now: 64)
        _ = policy.setMode(.automatic, now: 65)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 80).terminate, original)
    }

    func testDifferentInstanceClearsSignalFailureAndRequiresFreshConfirmation() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .failed(denied), now: 19)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 20).status, .suspected(count: 1))
        XCTAssertNil(policy.consume(.unresponsive(replacement), now: 22).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 24).terminate, replacement)
    }

    func testValidObservationClearsDetectorAttentionWithoutOffOn() {
        for issue in [Issue(stage: .checkResponsiveness, reason: .detectorUnavailable),
                      Issue(stage: .enumerateProcesses, reason: .invalidUserContext)] {
            var policy = Policy(mode: .automatic, now: 0)
            XCTAssertEqual(policy.consume(.unavailable(issue), now: 15).status, .needsAttention(issue))
            XCTAssertEqual(policy.consume(.unresponsive(original), now: 20).status, .suspected(count: 1))
            XCTAssertNil(policy.consume(.unresponsive(original), now: 22).terminate)
            XCTAssertEqual(policy.consume(.unresponsive(original), now: 24).terminate, original)
        }
    }

    func testSignalSuccessWaitsForOriginalExitAndNeverRepeatsSameInstance() {
        var policy = recoveringPolicy()
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 20).status, .waitingForExit)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 48.999).status, .waitingForExit)
        for now in [49.0, 80, 1_000] {
            let stuck = policy.consume(.unresponsive(original), now: now)
            XCTAssertEqual(stuck.status, .originalDidNotExit)
            XCTAssertEqual(stuck.nextDelay, 5)
            XCTAssertNil(stuck.terminate)
        }
    }

    func testHealthyOriginalIsUsableButDoesNotConfirmReplacementOrPermitAnotherSignal() {
        var policy = recoveringPolicy()
        for now in [20.0, 49, 55] {
            let healthy = policy.consume(.healthy(original), now: now)
            XCTAssertEqual(healthy.status, .healthy)
            XCTAssertEqual(healthy.nextDelay, 5)
            XCTAssertNil(healthy.terminate)
        }
        let hungAgain = policy.consume(.unresponsive(original), now: 60)
        XCTAssertEqual(hungAgain.status, .originalDidNotExit)
        XCTAssertEqual(hungAgain.nextDelay, 5)
        XCTAssertNil(hungAgain.terminate)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 65).status, .recovered)
    }

    func testOffOnPreservesSignalledInstanceAndRestartsVerificationDeadline() {
        var policy = recoveringPolicy()
        _ = policy.setMode(.off, now: 20)
        _ = policy.setMode(.automatic, now: 100)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 114).status, .warmingUp)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 115).status, .waitingForExit)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 144.999).status, .waitingForExit)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 145).status, .originalDidNotExit)
        XCTAssertNil(policy.consume(.unresponsive(original), now: 1_000).terminate)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 1_005).status, .recovered)
    }

    func testLastSignalledIdentityCannotBeReterminatedAfterRecoveryWasConfirmed() {
        var policy = recoveringPolicy()
        _ = policy.consume(.healthy(replacement), now: 20)
        let reappeared = policy.consume(.unresponsive(original), now: 1_000)
        XCTAssertEqual(reappeared.status, .originalDidNotExit)
        XCTAssertNil(reappeared.terminate)
    }

    func testServiceMayRemainAbsentIndefinitelyUntilHealthyReplacementAppears() {
        var policy = recoveringPolicy()
        for now in [20.0, 50, 1_000, 86_400] {
            let absent = policy.consume(.absent, now: now)
            XCTAssertEqual(absent.status, .waitingForReplacement)
            XCTAssertEqual(absent.nextDelay, 5)
            XCTAssertNil(absent.terminate)
        }
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 86_401).status, .recovered)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 86_406).status, .healthy)
    }

    func testChangedStartIdentityCanConfirmRecoveryEvenIfPIDWasReused() {
        var policy = recoveringPolicy()
        let reusedPID = Identity(pid: original.pid, uid: original.uid, startSeconds: 3,
                                 startMicroseconds: 30, executablePath: original.executablePath)
        XCTAssertEqual(policy.consume(.healthy(reusedPID), now: 20).status, .recovered)
    }

    func testUnresponsiveReplacementWaitsThirtySecondsAndCooldownThenConfirmsFreshly() {
        var policy = recoveringPolicy()
        for now in [20.0, 22, 30, 49.999] {
            XCTAssertEqual(policy.consume(.unresponsive(replacement), now: now).status, .waitingForReplacement)
        }
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 50).status, .cooldown(until: 79))
        XCTAssertNil(policy.consume(.unresponsive(replacement), now: 78.999).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 79).status, .suspected(count: 1))
        XCTAssertNil(policy.consume(.unresponsive(replacement), now: 81).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 83).terminate, replacement)
    }

    func testReplacementAbsenceUnknownOrIdentityChangeRestartsThirtySecondWindow() {
        for interruption in [CursorServiceObservation.absent, .unavailable(unknown), .unresponsive(identity(3))] {
            var policy = recoveringPolicy()
            _ = policy.consume(.unresponsive(replacement), now: 20)
            XCTAssertNil(policy.consume(interruption, now: 40).terminate)
            XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 49).status, .waitingForReplacement)
            XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 78.999).status, .waitingForReplacement)
            XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 79).status, .suspected(count: 1))
            XCTAssertNil(policy.consume(.unresponsive(replacement), now: 81).terminate)
            XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 83).terminate, replacement)
        }
    }

    func testReplacementFinalCheckFailureDoesNotLoseRecoveryEvidence() {
        var policy = recoveringPolicy()
        _ = policy.consume(.unresponsive(replacement), now: 20)
        XCTAssertEqual(qualify(&policy, identity: replacement, beginning: 79).terminate, replacement)
        _ = policy.recordTerminationResult(for: replacement, result: .deferred(transient), now: 83)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 84).status, .recovered)
    }

    func testReplacementFinalCheckCancellationDoesNotLoseRecoveryEvidence() {
        var policy = recoveringPolicy()
        _ = policy.consume(.unresponsive(replacement), now: 20)
        _ = qualify(&policy, identity: replacement, beginning: 79)
        _ = policy.recordTerminationResult(for: replacement, result: .cancelled, now: 83)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 84).status, .recovered)
    }

    func testCooldownUsesActualSignalTimeAndDoesNotBlockHealthyMonitoring() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .sent, now: 25, signalTime: 19)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 26).status, .recovered)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 27).status, .healthy)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 30).status, .cooldown(until: 79))
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 78.999).status, .cooldown(until: 79))
        XCTAssertEqual(qualify(&policy, identity: replacement, beginning: 79).terminate, replacement)
    }

    func testOriginalExitDeadlineUsesActualSignalTime() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .sent, now: 25, signalTime: 19)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 48.999).status, .waitingForExit)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 49).status, .originalDidNotExit)
    }

    func testThreeSignalWindowAutomaticallyExpiresAndRequiresFreshConfirmation() {
        var policy = exhaustedPolicy()
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 210).status, .rateLimited(until: 619))
        XCTAssertEqual(policy.consume(.healthy(identity(4)), now: 215).status, .healthy)
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 618.999).status, .rateLimited(until: 619))
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 619).status, .suspected(count: 1))
        XCTAssertNil(policy.consume(.unresponsive(identity(4)), now: 621).terminate)
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 623).terminate, identity(4))
    }

    func testOffSleepAndModeChangesCannotRefillSignalBudget() {
        var policy = exhaustedPolicy()
        _ = policy.setMode(.off, now: 200)
        _ = policy.setMode(.automatic, now: 201)
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 216).status, .rateLimited(until: 619))
        _ = policy.suspend(now: 220)
        _ = policy.resume(now: 230)
        _ = policy.setMode(.observe, now: 246)
        XCTAssertEqual(qualify(&policy, identity: identity(4), beginning: 247).status, .wouldRecover)
        _ = policy.setMode(.automatic, now: 252)
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 253).status, .rateLimited(until: 619))
    }

    func testUnresponsiveReplacementStillRespectsExhaustedSignalBudget() {
        var policy = exhaustedPolicy(confirmLastRecovery: false)
        _ = policy.consume(.unresponsive(identity(4)), now: 148)
        XCTAssertEqual(policy.consume(.unresponsive(identity(4)), now: 178).status, .rateLimited(until: 619))
        XCTAssertEqual(qualify(&policy, identity: identity(4), beginning: 619).terminate, identity(4))
    }

    func testDuplicateSignalCompletionDoesNotRestartCooldownOrRecoveryDeadline() {
        var policy = recoveringPolicy()
        _ = policy.recordTerminationResult(for: original, result: .sent, now: 30)
        XCTAssertEqual(policy.consume(.unresponsive(original), now: 49).status, .originalDidNotExit)
        _ = policy.consume(.healthy(replacement), now: 50)
        XCTAssertEqual(qualify(&policy, identity: replacement, beginning: 79).terminate, replacement)
    }

    func testWakeGraceRestartsConfirmationWithoutResettingCooldown() {
        var policy = recoveringPolicy()
        _ = policy.consume(.healthy(replacement), now: 20)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 21).status, .cooldown(until: 79))
        XCTAssertEqual(policy.suspend(now: 24).status, .suspended)
        XCTAssertNil(policy.consume(.unresponsive(replacement), now: 25).nextDelay)
        XCTAssertEqual(policy.resume(now: 30).status, .warmingUp)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 44).status, .warmingUp)
        XCTAssertEqual(policy.consume(.unresponsive(replacement), now: 45).status, .cooldown(until: 79))
        XCTAssertEqual(qualify(&policy, identity: replacement, beginning: 79).terminate, replacement)
    }

    func testRecoveryDeadlinesDoNotAgeAcrossSleepAndRepeatedResumeDoesNotExtendGrace() {
        var originalPolicy = recoveringPolicy()
        _ = originalPolicy.suspend(now: 20)
        _ = originalPolicy.resume(now: 100)
        XCTAssertEqual(originalPolicy.consume(.unresponsive(original), now: 114).status, .warmingUp)
        XCTAssertEqual(originalPolicy.consume(.unresponsive(original), now: 115).status, .waitingForExit)
        XCTAssertEqual(originalPolicy.consume(.unresponsive(original), now: 145).status, .originalDidNotExit)

        var replacementPolicy = recoveringPolicy()
        _ = replacementPolicy.consume(.unresponsive(replacement), now: 20)
        _ = replacementPolicy.suspend(now: 21)
        _ = replacementPolicy.resume(now: 100)
        _ = replacementPolicy.resume(now: 110)
        XCTAssertEqual(replacementPolicy.consume(.unresponsive(replacement), now: 115).status, .waitingForReplacement)
        XCTAssertEqual(replacementPolicy.consume(.unresponsive(replacement), now: 144.999).status, .waitingForReplacement)
        XCTAssertEqual(qualify(&replacementPolicy, identity: replacement, beginning: 145).terminate, replacement)
    }

    func testTurningOffCancelsPendingRequestAndIgnoresItsLateResult() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.setMode(.off, now: 19)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .deferred(transient), now: 20).status, .off)
        _ = policy.setMode(.automatic, now: 21)
        XCTAssertEqual(qualify(&policy, identity: original, beginning: 36).terminate, original)
    }

    func testSignalCompletionDuringSleepStillRequiresFreshRecoveryEvidence() {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.suspend(now: 19)
        XCTAssertEqual(policy.recordTerminationResult(for: original, result: .sent, now: 20).status, .suspended)
        _ = policy.resume(now: 100)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 114).status, .warmingUp)
        XCTAssertEqual(policy.consume(.healthy(replacement), now: 115).status, .recovered)
    }

    func testIssueClassificationDoesNotConfuseReadPermissionWithSignalPermission() {
        XCTAssertFalse(Issue(stage: .inspectProcess, reason: .systemError, code: 1).requiresAttention)
        XCTAssertTrue(denied.requiresAttention)
        XCTAssertTrue(Issue(stage: .checkResponsiveness, reason: .detectorUnavailable).requiresAttention)
        XCTAssertTrue(Issue(stage: .enumerateProcesses, reason: .invalidUserContext).requiresAttention)
        XCTAssertEqual(denied.diagnosticDescription, "sendSignal.systemError code=1 pid=101")
    }

    private func recoveringPolicy() -> Policy {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .sent, now: 19)
        return policy
    }

    private func retryingPolicy() -> Policy {
        var policy = Policy(mode: .automatic, now: 0)
        _ = qualify(&policy, identity: original, beginning: 15)
        _ = policy.recordTerminationResult(for: original, result: .deferred(transient), now: 19)
        return policy
    }

    private func exhaustedPolicy(confirmLastRecovery: Bool = true) -> Policy {
        var policy = Policy(mode: .automatic, now: 0)
        for index in 0..<3 {
            let target = identity(index + 1)
            let start = 15.0 + Double(index) * 64
            XCTAssertEqual(qualify(&policy, identity: target, beginning: start).terminate, target)
            _ = policy.recordTerminationResult(for: target, result: .sent, now: start + 4)
            if index < 2 || confirmLastRecovery {
                XCTAssertEqual(policy.consume(.healthy(identity(index + 2)), now: start + 5).status, .recovered)
            }
        }
        return policy
    }

    private func identity(_ number: Int) -> Identity {
        Identity(pid: Int32(100 + number), uid: 501, startSeconds: UInt64(number),
                 startMicroseconds: UInt64(number * 10), executablePath: original.executablePath)
    }

    private func qualify(_ policy: inout Policy, identity: Identity, beginning: TimeInterval) -> Policy.Decision {
        _ = policy.consume(.unresponsive(identity), now: beginning)
        _ = policy.consume(.unresponsive(identity), now: beginning + 2)
        return policy.consume(.unresponsive(identity), now: beginning + 4)
    }
}
