import Carbon
import XCTest
@testable import Input_Source_Pro

@MainActor
final class InputSourceDeduplicationTests: XCTestCase {
    func testResolvedSelectionRejectsAChangedActualSourceBeforeAttempting() {
        var actual = "late-completion"
        var steps: [String] = []
        let selected = InputSourceSwitcher.selectResolvedInputSource(
            resolve: {
                steps.append("resolve")
                actual = "manual-choice"
                return "current-rule"
            },
            authorizeSelection: {
                steps.append("authorize")
                return actual == "late-completion"
            },
            onSelectionAttempt: { steps.append("attempt") },
            select: { _ in steps.append("select"); return true }
        )

        XCTAssertFalse(selected)
        XCTAssertEqual(actual, "manual-choice")
        XCTAssertEqual(steps, ["resolve", "authorize"])
    }

    func testResolvedSelectionRejectsAuthorizationThatExpiresDuringResolution() {
        var now = 0.5
        var attempts = 0
        var selections = 0
        let selected = InputSourceSwitcher.selectResolvedInputSource(
            resolve: { now = 1; return "target" },
            authorizeSelection: { now < 1 },
            onSelectionAttempt: { attempts += 1 },
            select: { _ in selections += 1; return true }
        )

        XCTAssertFalse(selected)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(selections, 0)
    }

    func testResolvedSelectionAuthorizesBeforeRecordingAttemptAndPreservesNativeResult() {
        for nativeResult in [false, true] {
            var steps: [String] = []
            let selected = InputSourceSwitcher.selectResolvedInputSource(
                resolve: { steps.append("resolve"); return "resolved-target" },
                authorizeSelection: { steps.append("authorize"); return true },
                onSelectionAttempt: { steps.append("attempt") },
                select: { target in
                    XCTAssertEqual(target, "resolved-target")
                    steps.append("select")
                    return nativeResult
                }
            )

            XCTAssertEqual(selected, nativeResult)
            XCTAssertEqual(steps, ["resolve", "authorize", "attempt", "select"])
        }
    }

    func testUnresolvedTargetDoesNotAuthorizeOrRecordAnAttempt() {
        let selected = InputSourceSwitcher.selectResolvedInputSource(
            resolve: { nil as String? },
            authorizeSelection: { XCTFail("No native target is available"); return true },
            onSelectionAttempt: { XCTFail("No selection was attempted") },
            select: { _ in XCTFail("There is no source to select"); return true }
        )
        XCTAssertFalse(selected)
    }

    func testOrdinarySelectionKeepsOneActualReadAndItsExistingAttemptOrder() {
        var steps: [String] = []
        let selected = InputSourceVM.selectIfNeeded(
            "target",
            readActual: { steps.append("read"); return "current" },
            performSelection: { target in
                InputSourceSwitcher.selectResolvedInputSource(
                    resolve: { steps.append("resolve"); return target },
                    select: { _ in steps.append("select"); return true }
                )
            },
            onSelectionAttempt: { steps.append("attempt") }
        )

        XCTAssertTrue(selected)
        XCTAssertEqual(steps, ["read", "attempt", "resolve", "select"])
    }

    func testGuardedSelectionRecordsAttemptOnlyAtTheResolvedBoundary() {
        var steps: [String] = []
        let selected = InputSourceVM.selectIfNeeded(
            "target",
            readActual: { steps.append("read"); return "late-completion" },
            performSelection: { target in
                InputSourceSwitcher.selectResolvedInputSource(
                    resolve: { steps.append("resolve"); return target },
                    authorizeSelection: { steps.append("authorize"); return true },
                    onSelectionAttempt: { steps.append("attempt") },
                    select: { _ in steps.append("select"); return true }
                )
            }
        )

        XCTAssertTrue(selected)
        XCTAssertEqual(steps, ["read", "resolve", "authorize", "attempt", "select"])
    }

    func testCompleteSavedIdentityCannotResolveToAnotherProviderWithSameMode() {
        let identities: [(sourceID: String, inputModeID: String?)] = [
            ("method.first", "shared.mode"), ("method.requested", "shared.mode"),
        ]
        XCTAssertEqual(InputSource.resolvedSourceIndex("method.requested::shared.mode", in: identities), 1)
        XCTAssertNil(InputSource.resolvedSourceIndex("method.missing::shared.mode", in: identities))
        XCTAssertEqual(InputSource.resolvedSourceIndex("method.requested", in: identities), 1)
        XCTAssertEqual(InputSource.resolvedSourceIndex("shared.mode", in: identities), 0)
    }

    func testSharedModeIDDoesNotSelectADifferentInputMethod() throws {
        let first = InputSourceSwitcher.Descriptor(localizedName: "First", inputSourceID: "method.first",
                                                  inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        let requested = InputSourceSwitcher.Descriptor(localizedName: "Requested", inputSourceID: "method.requested",
                                                      inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        let result = try XCTUnwrap(InputSourceSwitcher.matchingSource(
            sourceID: requested.inputSourceID, inputModeID: requested.inputModeID,
            in: [first, requested], describe: { $0 }
        ))
        XCTAssertEqual(result.inputSourceID, requested.inputSourceID)
    }

    func testMissingRequestedSourceDoesNotFallBackToAnotherMethodsMode() {
        let other = InputSourceSwitcher.Descriptor(localizedName: "Other", inputSourceID: "method.other",
                                                  inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        XCTAssertNil(InputSourceSwitcher.matchingSource(
            sourceID: "method.missing", inputModeID: "shared.mode", in: [other], describe: { $0 }
        ))
    }

    func testInputSourceSelectionRejectsUnavailableOrWrongMode() {
        let unavailable = InputSourceSwitcher.Descriptor(localizedName: "Unavailable", inputSourceID: "method.target",
                                                        inputModeID: "wanted", isEnabled: true, isSelectable: false)
        let otherMode = InputSourceSwitcher.Descriptor(localizedName: "Other mode", inputSourceID: "method.target",
                                                      inputModeID: "other", isEnabled: true, isSelectable: true)
        XCTAssertNil(InputSourceSwitcher.matchingSource(
            sourceID: "method.target", inputModeID: "wanted", in: [unavailable, otherMode], describe: { $0 }
        ))
    }

    func testCollapsesInputSourcesSharingPersistentIdentifier() {
        let tis = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let first = InputSource(tisInputSource: tis)
        let duplicate = InputSource(tisInputSource: tis)

        // Precondition: two InputSources wrapping the same TIS object share an identity.
        XCTAssertEqual(first.persistentIdentifier, duplicate.persistentIdentifier)

        let result = InputSource.deduplicatedByPersistentIdentifier([first, duplicate])

        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.persistentIdentifier, first.persistentIdentifier)
    }

    func testPreservesFirstOccurrenceOrderWhileDroppingDuplicates() throws {
        let unique = InputSource.sources
        try XCTSkipIf(unique.count < 2, "Need at least two distinct input sources for this test")

        // Interleave each source with a duplicate wrapping the same TIS object: [a, a, b, b, …].
        let withDuplicates = unique.flatMap { source in
            [source, InputSource(tisInputSource: source.tisInputSource)]
        }

        let result = InputSource.deduplicatedByPersistentIdentifier(withDuplicates)

        XCTAssertEqual(
            result.map(\.persistentIdentifier),
            unique.map(\.persistentIdentifier)
        )
    }
}
