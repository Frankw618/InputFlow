import Carbon
import Cocoa

@MainActor
final class InputSource {
    private static let persistentIdentifierSeparator = "::"

    let tisInputSource: TISInputSource

    var id: String { tisInputSource.id }
    var name: String { tisInputSource.name }
    var inputModeID: String? { tisInputSource.inputModeID }
    var persistentIdentifier: String {
        if let inputModeID = normalizedInputModeID {
            return "\(id)\(Self.persistentIdentifierSeparator)\(inputModeID)"
        }

        return id
    }

    static func bundledIcon(for sourceID: String) -> NSImage? {
        switch sourceID {
        case "com.apple.keylayout.US": return NSImage(named: "F2E5DCED-0628-4491-A683-BAD29FBAE546")
        case "com.apple.inputmethod.SCIM.ITABC": return NSImage(named: "2C36545F-B948-45CA-8814-6AA884AF4414")
        default: return nil
        }
    }

    // Keep the two personal source icons. Other enabled sources can supply
    // their own local image through TIS without an extra compatibility table.
    private(set) lazy var icon: NSImage? = {
        if let image = Self.bundledIcon(for: id) { return image.markTemplateIfGrayScaleOrPdf() }
        guard let url = tisInputSource.iconImageURL, url.isFileURL else { return nil }
        return NSImage(contentsOf: url)?.markTemplateIfGrayScaleOrPdf(url: url)
    }()

    init(tisInputSource: TISInputSource) {
        self.tisInputSource = tisInputSource
    }

    private var normalizedInputModeID: String? {
        InputSourceSwitcher.normalizedMode(inputModeID)
    }
}

extension InputSource: @preconcurrency Equatable {
    static func == (lhs: InputSource, rhs: InputSource) -> Bool {
        return lhs.persistentIdentifier == rhs.persistentIdentifier
    }
}

extension InputSource {
    @MainActor
    static func getCurrentInputSource() -> InputSource {
        return InputSource(tisInputSource: TISCopyCurrentKeyboardInputSource().takeRetainedValue())
    }

    static func resolvePersistedIdentifier(_ persistedIdentifier: String?) -> InputSource? {
        guard let persistedIdentifier, !persistedIdentifier.isEmpty else { return nil }

        let sources = Self.sources
        return resolvePersistedIdentifier(persistedIdentifier, in: sources)
    }

    /// Reuse a caller's source snapshot for selection and menu contents.
    static func resolvePersistedIdentifier(
        _ persistedIdentifier: String,
        in sources: [InputSource]
    ) -> InputSource? {
        guard let index = resolvedSourceIndex(
            persistedIdentifier,
            in: sources.map { (sourceID: $0.id, inputModeID: $0.normalizedInputModeID) }
        ) else { return nil }
        return sources[index]
    }

    static func resolvedSourceIndex(
        _ persistedIdentifier: String,
        in identifiers: [(sourceID: String, inputModeID: String?)]
    ) -> Int? {
        guard !persistedIdentifier.isEmpty else { return nil }
        if let separator = persistedIdentifier.range(of: persistentIdentifierSeparator) {
            let sourceID = String(persistedIdentifier[..<separator.lowerBound])
            let inputModeID = String(persistedIdentifier[separator.upperBound...])
            guard !sourceID.isEmpty, !inputModeID.isEmpty else { return nil }
            // A complete saved identity must not silently move to a different
            // provider if its original input method is unavailable.
            return identifiers.firstIndex { $0.sourceID == sourceID && $0.inputModeID == inputModeID }
        }

        // Current rules contain both bare source IDs and source/mode pairs.
        // Never use the mode alone to guess a missing provider.
        return identifiers.firstIndex { $0.sourceID == persistedIdentifier }
    }
}

extension InputSource {
    static var sources: [InputSource] {
        let inputSourceNSArray = TISCreateInputSourceList(nil, false).takeRetainedValue() as NSArray
        guard let inputSourceList = inputSourceNSArray as? [TISInputSource] else { return [] }

        let selectableSources = inputSourceList
            .filter {
                $0.category == kTISCategoryKeyboardInputSource as String &&
                    $0.isEnabled && $0.isSelectable && !$0.id.isEmpty
            }
            .map { InputSource(tisInputSource: $0) }

        return deduplicatedByPersistentIdentifier(selectableSources)
    }

    /// Removes input sources that share the same `persistentIdentifier`, keeping the first
    /// occurrence and preserving order. macOS TIS can return multiple distinct objects with
    /// identical logical identity (same source ID + input mode ID), which would otherwise
    /// surface as duplicate entries in the candidate list. See issue #116.
    static func deduplicatedByPersistentIdentifier(_ sources: [InputSource]) -> [InputSource] {
        var seen = Set<String>()
        return sources.filter { seen.insert($0.persistentIdentifier).inserted }
    }
}
