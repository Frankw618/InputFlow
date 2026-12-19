import Carbon
import Foundation

enum SelectionAuthorization: Equatable {
    case allowed, pendingFocus, pendingSource, revoked
}

enum InputSelectionResult: Equatable {
    case unchanged, unavailable, revoked, pendingFocus, pendingSource, accepted
    case rejected(OSStatus)

    init(status: OSStatus) {
        self = status == noErr ? .accepted : .rejected(status)
    }

    var retryable: Bool {
        // The documented TIS paramErr means nonselectable. Never guess about
        // unknown statuses or retry an accepted asynchronous input method.
        guard case let .rejected(status) = self else { return false }
        return status == kEAGAINErr || status == kEBUSYErr
    }
}

@MainActor
enum InputSourceSwitcher {
    struct Descriptor {
        let inputSourceID: String
        let inputModeID: String?
        let isEnabled: Bool
        let isSelectable: Bool
    }

    private static func descriptor(_ source: InputSource) -> Descriptor {
        Descriptor(
            inputSourceID: source.id,
            inputModeID: source.inputModeID,
            isEnabled: source.tisInputSource.isEnabled == true,
            isSelectable: source.tisInputSource.isSelectable == true
        )
    }

    nonisolated static func normalizedMode(_ value: String?) -> String? {
        value.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func matchingSource<Source>(
        sourceID: String,
        inputModeID: String?,
        in sources: [Source],
        describe: (Source) -> Descriptor
    ) -> Source? {
        guard !sourceID.isEmpty else { return nil }
        let requestedMode = normalizedMode(inputModeID)
        return sources.first { source in
            let candidate = describe(source)
            let candidateMode = normalizedMode(candidate.inputModeID)
            // A mode ID describes a usage class and can be shared by different
            // input methods. Preserve the complete selected source identity.
            return candidate.isEnabled && candidate.isSelectable
                && candidate.inputSourceID == sourceID && candidateMode == requestedMode
        }
    }

    static func switchToInputSource(
        _ inputSource: InputSource,
        expected: InputSource,
        authorizeSelection: (() -> SelectionAuthorization)? = nil,
        onSelectionAttempt: () -> Void = {}
    ) -> InputSelectionResult {
        guard let sources = InputSource.selectableSources() else { return .pendingSource }
        return selectResolvedInputSource(
            resolve: {
                let target = matchingSource(
                    sourceID: inputSource.id, inputModeID: inputSource.inputModeID,
                    in: sources, describe: descriptor
                )?.tisInputSource
                if target == nil {
                    InputSourceDiagnostics.record("switch.unavailable source=\(inputSource.id) mode=\(inputSource.inputModeID ?? "nil")")
                }
                return target
            },
            authorizeSelection: {
                // Guarded requests read the source after verifying focus and
                // check the deadline last. No further AX/TIS query may follow.
                if let authorizeSelection { return authorizeSelection() }
                return InputSource.getCurrentInputSource() == expected ? .allowed : .revoked
            },
            onSelectionAttempt: onSelectionAttempt,
            select: { source in
                let status = TISSelectInputSource(source)
                InputSourceDiagnostics.record("switch.TISSelect source=\(source.id) status=\(status)")
                return InputSelectionResult(status: status)
            }
        )
    }

    /// Resolve the live native target before checking time-sensitive authority.
    /// The next operation after recording the attempt is the native selection.
    static func selectResolvedInputSource<Source>(
        resolve: () -> Source?,
        authorizeSelection: (() -> SelectionAuthorization)? = nil,
        onSelectionAttempt: () -> Void = {},
        select: (Source) -> InputSelectionResult
    ) -> InputSelectionResult {
        guard let target = resolve() else { return .unavailable }
        switch authorizeSelection?() ?? .allowed {
        case .allowed: break
        case .pendingFocus: return .pendingFocus
        case .pendingSource: return .pendingSource
        case .revoked: return .revoked
        }
        onSelectionAttempt()
        return select(target)
    }
}
