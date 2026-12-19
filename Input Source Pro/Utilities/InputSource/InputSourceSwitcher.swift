import Carbon
import Foundation

@MainActor
enum InputSourceSwitcher {
    struct Descriptor: CustomStringConvertible {
        let localizedName: String
        let inputSourceID: String
        let inputModeID: String?
        let isEnabled: Bool
        let isSelectable: Bool

        var description: String {
            let mode = inputModeID ?? "nil"
            return "\(localizedName) | sourceID=\(inputSourceID) | modeID=\(mode) | enabled=\(isEnabled) | selectable=\(isSelectable)"
        }
    }

    private static let logger = ISPLogger(category: String(describing: InputSourceSwitcher.self))

    static func discoverInputSources() -> [Descriptor] {
        inputSourceList().map(descriptor)
    }

    private static func descriptor(_ source: TISInputSource) -> Descriptor {
        Descriptor(
            localizedName: source.name,
            inputSourceID: source.id,
            inputModeID: source.inputModeID,
            isEnabled: source.isEnabled,
            isSelectable: source.isSelectable
        )
    }

    static func matchingSource<Source>(
        sourceID: String,
        inputModeID: String?,
        in sources: [Source],
        describe: (Source) -> Descriptor
    ) -> Source? {
        sources.first { source in
            let candidate = describe(source)
            let requestedMode = inputModeID.flatMap { $0.isEmpty ? nil : $0 }
            let candidateMode = candidate.inputModeID.flatMap { $0.isEmpty ? nil : $0 }
            // A mode ID describes a usage class and can be shared by different
            // input methods. Preserve the complete selected source identity.
            return candidate.isEnabled && candidate.isSelectable
                && candidate.inputSourceID == sourceID && candidateMode == requestedMode
        }
    }

    static func logAvailableInputSources() {
        let sources = discoverInputSources()
        let description = sources.map(\.description).joined(separator: "\n")
        logger.debug { "Discovered input sources (\(sources.count)):\n\(description)" }
    }

    @discardableResult
    static func switchToInputSource(sourceID: String) -> Bool {
        guard let target = resolveInputSourceBySourceID(sourceID) else {
            logger.debug { "No input source found for sourceID=\(sourceID)" }
            return false
        }
        return selectInputSource(target)
    }

    @discardableResult
    static func switchToInputMode(modeID: String) -> Bool {
        guard let target = inputSourceList().first(where: { $0.inputModeID == modeID && $0.isSelectable }) else {
            logger.debug { "No input source found for modeID=\(modeID)" }
            return false
        }
        return selectInputSource(target)
    }

    @discardableResult
    static func switchToInputSource(
        _ inputSource: InputSource,
        authorizeSelection: (() -> Bool)? = nil,
        onSelectionAttempt: () -> Void = {}
    ) -> Bool {
        selectResolvedInputSource(
            resolve: {
                let target = matchingSource(
                    sourceID: inputSource.id, inputModeID: inputSource.inputModeID,
                    in: inputSourceList(), describe: descriptor
                )
                if target == nil {
                    InputSourceDiagnostics.record("switch.unavailable source=\(inputSource.id) mode=\(inputSource.inputModeID ?? "nil")")
                }
                return target
            },
            authorizeSelection: authorizeSelection,
            onSelectionAttempt: onSelectionAttempt,
            select: selectInputSource
        )
    }

    /// Resolve the live native target before checking time-sensitive authority.
    /// The native adapter and isolated fixtures share this final write boundary.
    static func selectResolvedInputSource<Source>(
        resolve: () -> Source?,
        authorizeSelection: (() -> Bool)? = nil,
        onSelectionAttempt: () -> Void = {},
        select: (Source) -> Bool
    ) -> Bool {
        guard let target = resolve(), authorizeSelection?() ?? true else { return false }
        onSelectionAttempt()
        return select(target)
    }

    private static func selectInputSource(_ source: TISInputSource) -> Bool {
        InputSourceDiagnostics.record("switch.target source=\(source.id) mode=\(source.inputModeID ?? "nil")")
        let status = TISSelectInputSource(source)
        InputSourceDiagnostics.record("switch.TISSelect source=\(source.id) status=\(status)")
        if status != noErr {
            logger.debug { "TISSelectInputSource failed with status \(status)" }
        }
        return status == noErr
    }

    private static func resolveInputSourceBySourceID(_ sourceID: String) -> TISInputSource? {
        let matches = inputSourceList().filter { $0.id == sourceID && $0.isSelectable }
        if matches.count > 1 {
            logger.debug { "Multiple input sources found for sourceID=\(sourceID). Prefer inputModeID selection." }
        }
        return matches.first(where: { $0.inputModeID == nil }) ?? matches.first
    }

    private static func inputSourceList() -> [TISInputSource] {
        let sources = TISCreateInputSourceList(nil, false).takeRetainedValue() as NSArray
        return sources as? [TISInputSource] ?? []
    }
}
