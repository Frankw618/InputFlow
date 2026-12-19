import Carbon
import Combine
import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class InputSourceDeduplicationTests: XCTestCase {
    func testMissingPropertiesCannotMasqueradeAsAUserDisablingOneKeyboard() {
        let category = kTISCategoryKeyboardInputSource as String
        typealias Flags = (String?, Bool?, Bool?)
        func list(_ second: Flags) -> [String]? {
            InputSource.selectableKeyboards(in: ["US", "Pinyin"]) { item in
                item == "US" ? (category, true, true) : second
            }
        }
        XCTAssertNil(list((nil, true, true)))
        XCTAssertNil(list((category, nil, true)))
        XCTAssertNil(list((category, true, nil)))
        XCTAssertEqual(list((category, true, true)), ["US", "Pinyin"])
        XCTAssertEqual(list((category, false, true)), ["US"])
        XCTAssertEqual(list((category, true, false)), ["US"])
        XCTAssertEqual(list(("unrelated", nil, nil)), ["US"])
    }

    func testLivePinyinRequiresAModeWhileStoredBareIDsAndUSLayoutsRemainUsable() {
        let mode = kTISTypeKeyboardInputMode as String
        let layout = kTISTypeKeyboardLayout as String
        let us = "com.apple.keylayout.US"
        let pinyin = "com.apple.inputmethod.SCIM.ITABC"
        XCTAssertFalse(InputSource.hasCompleteIdentity(sourceID: "", type: layout, inputModeID: nil))
        XCTAssertFalse(InputSource.hasCompleteIdentity(sourceID: pinyin, type: nil, inputModeID: nil))
        XCTAssertFalse(InputSource.hasCompleteIdentity(sourceID: pinyin, type: mode, inputModeID: ""))
        XCTAssertFalse(InputSource.hasCompleteIdentity(sourceID: pinyin, type: mode, inputModeID: nil))
        XCTAssertTrue(InputSource.hasCompleteIdentity(sourceID: us, type: layout, inputModeID: nil))
        XCTAssertTrue(InputSource.hasCompleteIdentity(sourceID: pinyin, type: mode, inputModeID: pinyin))
        let list = [(sourceID: us, inputModeID: nil), (sourceID: pinyin, inputModeID: pinyin)]
        for stored in [pinyin, pinyin + "::" + pinyin] {
            XCTAssertEqual(InputSource.resolvedSourceIndex(stored, in: list), 1)
        }
    }

    func testIncompleteSelectableListCannotInvalidateRestoreHistory() throws {
        let suite = "InputFlow.SourceEnumeration." + UUID().uuidString
        let isolated = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { isolated.removePersistentDomain(forName: suite) }
        let permission = PermissionsVM(check: { true }, refreshEvents: Empty().eraseToAnyPublisher())
        let vm = PreferencesVM(permissionsVM: permission, preferences: Preferences(defaults: isolated)) { container in
            try container.persistentStoreCoordinator.addPersistentStore(ofType: NSInMemoryStoreType,
                configurationName: nil, at: nil)
        }
        XCTAssertNil(vm.startupError)
        let app = AppKind.normal(app: .current)
        let key = try XCTUnwrap(app.getId())
        let available = try XCTUnwrap(InputSource.selectableSources())
        let actual = try XCTUnwrap(available.first)
        let remembered = try XCTUnwrap(available.last)
        XCTAssertNotEqual(actual, remembered)
        vm.update {
            $0.isRestorePreviouslyUsedInputSource = true
            $0.systemWideDefaultKeyboardId = actual.persistentIdentifier
        }
        vm.appKeyboardCache.save(app, keyboard: remembered)
        for incomplete: [InputSource]? in [nil, []] {
            var reads = 0
            let decision = PreferencesVM.KeyboardDecision(vm) { reads += 1; return incomplete }
            XCTAssertFalse(decision.sourcesReady)
            XCTAssertNil(decision.selection(for: app))
            decision.remember(actual, for: app)
            XCTAssertEqual(reads, 1)
            XCTAssertEqual(vm.appKeyboardCache.sourceID(for: key), remembered.persistentIdentifier)
        }
        let resumed = PreferencesVM.KeyboardDecision(vm) { available }
        XCTAssertEqual(resumed.selection(for: app)?.inputSource, remembered)
    }

    func testMissingSourceIdentityNeverPermitsNativeWrites() {
        for (current, target) in [("", "US"), ("US", ""), ("", "")] {
            XCTAssertEqual(InputSourceVM.selectIfNeeded(target, readActual: { current },
                                                         isIdentified: { !$0.isEmpty }) { _ in
                XCTFail("No selection may use an unknown ID")
                return .accepted
            }, .revoked)
        }
    }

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
                return actual == "late-completion" ? .allowed : .revoked
            },
            onSelectionAttempt: { steps.append("attempt") },
            select: { _ in steps.append("select"); return .accepted }
        )

        XCTAssertEqual(selected, .revoked)
        XCTAssertEqual(actual, "manual-choice")
        XCTAssertEqual(steps, ["resolve", "authorize"])
    }

    func testResolvedSelectionRejectsAuthorizationThatExpiresDuringResolution() {
        var now = 0.5
        var attempts = 0
        var selections = 0
        let selected = InputSourceSwitcher.selectResolvedInputSource(
            resolve: { now = 1; return "target" },
            authorizeSelection: { now < 1 ? .allowed : .revoked },
            onSelectionAttempt: { attempts += 1 },
            select: { _ in selections += 1; return .accepted }
        )

        XCTAssertEqual(selected, .revoked)
        XCTAssertEqual(attempts, 0)
        XCTAssertEqual(selections, 0)
    }

    func testResolvedSelectionAuthorizesBeforeRecordingAttemptAndPreservesNativeResult() {
        for nativeResult in [InputSelectionResult.rejected(-50), .accepted] {
            var steps: [String] = []
            let selected = InputSourceSwitcher.selectResolvedInputSource(
                resolve: { steps.append("resolve"); return "resolved-target" },
                authorizeSelection: { steps.append("authorize"); return .allowed },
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
            authorizeSelection: { XCTFail("No native target is available"); return .allowed },
            onSelectionAttempt: { XCTFail("No selection was attempted") },
            select: { _ in XCTFail("There is no source to select"); return .accepted }
        )
        XCTAssertEqual(selected, .unavailable)
    }

    func testOrdinarySelectionRecordsAttemptAtResolvedBoundary() {
        var steps: [String] = []
        let selected = InputSourceVM.selectIfNeeded(
            "target",
            readActual: { steps.append("read"); return "current" },
            performSelection: { target in
                InputSourceSwitcher.selectResolvedInputSource(
                    resolve: { steps.append("resolve"); return target },
                    onSelectionAttempt: { steps.append("attempt") },
                    select: { _ in steps.append("select"); return .accepted }
                )
            }
        )

        XCTAssertEqual(selected, .accepted)
        XCTAssertEqual(steps, ["read", "resolve", "attempt", "select"])
    }

    func testGuardedSelectionRecordsAttemptOnlyAtTheResolvedBoundary() {
        var steps: [String] = []
        let selected = InputSourceVM.selectIfNeeded(
            "target",
            readActual: { steps.append("read"); return "late-completion" },
            performSelection: { target in
                InputSourceSwitcher.selectResolvedInputSource(
                    resolve: { steps.append("resolve"); return target },
                    authorizeSelection: { steps.append("authorize"); return .allowed },
                    onSelectionAttempt: { steps.append("attempt") },
                    select: { _ in steps.append("select"); return .accepted }
                )
            }
        )

        XCTAssertEqual(selected, .accepted)
        XCTAssertEqual(steps, ["read", "resolve", "authorize", "attempt", "select"])
    }

    func testCompleteSavedIdentityCannotResolveToAnotherProviderWithSameMode() {
        let identities: [(sourceID: String, inputModeID: String?)] = [
            ("method.first", "shared.mode"), ("method.requested", "shared.mode"),
        ]
        XCTAssertEqual(InputSource.resolvedSourceIndex("method.requested::shared.mode", in: identities), 1)
        XCTAssertNil(InputSource.resolvedSourceIndex("method.missing::shared.mode", in: identities))
        XCTAssertEqual(InputSource.resolvedSourceIndex("method.requested", in: identities), 1)
        XCTAssertNil(InputSource.resolvedSourceIndex("shared.mode", in: identities))
        XCTAssertNil(InputSource.resolvedSourceIndex("method.first::", in: identities))
        XCTAssertNil(InputSource.resolvedSourceIndex("::shared.mode", in: identities))
        XCTAssertNil(InputSource.resolvedSourceIndex("", in: [("", nil)]))
    }

    func testBothCurrentPinyinSpellingsAndUSResolveToTheirExactSources() {
        let pinyin = "com.apple.inputmethod.SCIM.ITABC"
        let us = "com.apple.keylayout.US"
        let inputs: [(String, String?)] = [(us, nil), (pinyin, pinyin)]
        XCTAssertEqual(InputSource.resolvedSourceIndex(us, in: inputs), 0)
        XCTAssertEqual(InputSource.resolvedSourceIndex(pinyin, in: inputs), 1)
        XCTAssertEqual(InputSource.resolvedSourceIndex("\(pinyin)::\(pinyin)", in: inputs), 1)
        XCTAssertNil(InputSource.resolvedSourceIndex("\(pinyin)::\(us)", in: inputs))
    }

    func testSharedModeIDDoesNotSelectADifferentInputMethod() throws {
        let first = InputSourceSwitcher.Descriptor(inputSourceID: "method.first",
                                                  inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        let requested = InputSourceSwitcher.Descriptor(inputSourceID: "method.requested",
                                                      inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        let result = try XCTUnwrap(InputSourceSwitcher.matchingSource(
            sourceID: requested.inputSourceID, inputModeID: requested.inputModeID,
            in: [first, requested], describe: { $0 }
        ))
        XCTAssertEqual(result.inputSourceID, requested.inputSourceID)
    }

    func testMissingRequestedSourceDoesNotFallBackToAnotherMethodsMode() {
        let other = InputSourceSwitcher.Descriptor(inputSourceID: "method.other",
                                                  inputModeID: "shared.mode", isEnabled: true, isSelectable: true)
        XCTAssertNil(InputSourceSwitcher.matchingSource(
            sourceID: "method.missing", inputModeID: "shared.mode", in: [other], describe: { $0 }
        ))
    }

    func testInputSourceSelectionRejectsUnavailableOrWrongMode() {
        let unavailable = InputSourceSwitcher.Descriptor(inputSourceID: "method.target",
                                                        inputModeID: "wanted", isEnabled: true, isSelectable: false)
        let otherMode = InputSourceSwitcher.Descriptor(inputSourceID: "method.target",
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
