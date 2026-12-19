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
        inputSourceList().map { source in
            Descriptor(
                localizedName: source.name,
                inputSourceID: source.id,
                inputModeID: source.inputModeID,
                isEnabled: source.isEnabled,
                isSelectable: source.isSelectable
            )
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
    static func switchToInputSource(_ inputSource: InputSource) -> Bool {
        // Resolve a specific input mode freshly, preserving mode selection for
        // input methods whose modes share one input-source bundle identifier.
        if let modeID = inputSource.inputModeID {
            return switchToInputMode(modeID: modeID)
        } else {
            return selectInputSource(inputSource.tisInputSource)
        }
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
