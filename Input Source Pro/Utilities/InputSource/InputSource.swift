import Carbon
import Cocoa

@MainActor
final class InputSource {
    private static let persistentIdentifierSeparator = "::"

    let tisInputSource: TISInputSource

    let id: String
    var name: String { tisInputSource.name }
    let inputModeID: String?
    let isIdentified: Bool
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
        // A later transient TIS failure cannot change a captured baseline.
        id = tisInputSource.id
        inputModeID = tisInputSource.inputModeID
        isIdentified = Self.hasCompleteIdentity(sourceID: id, type: tisInputSource.inputSourceType,
                                                inputModeID: inputModeID)
    }

    /// A physical layout can legitimately lack a mode. A live input mode
    /// without its mode ID must not be confused with a stored bare source ID.
    static func hasCompleteIdentity(sourceID: String, type: String?, inputModeID: String?) -> Bool {
        guard !sourceID.isEmpty, let type, !type.isEmpty else { return false }
        return type != kTISTypeKeyboardInputMode as String || InputSourceSwitcher.normalizedMode(inputModeID) != nil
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
    /// Incomplete reads are never keyboard identities or evidence of a choice.
    static func getCurrentInputSource() -> InputSource? {
        guard let raw = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
        let source = InputSource(tisInputSource: raw)
        return source.isIdentified ? source : nil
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
            in: sources.map(\.identity)
        ) else { return nil }
        return sources[index]
    }

    private var identity: (sourceID: String, inputModeID: String?) { (id, normalizedInputModeID) }

    static func sourceResolver(in sources: [InputSource]) -> (String?) -> String? {
        let identifiers = sources.map(\.identity)
        return { rawID in
            guard let rawID, !rawID.isEmpty,
                  let index = resolvedSourceIndex(rawID, in: identifiers) else { return nil }
            return sources[index].persistentIdentifier
        }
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
    /// UI callers can display an empty picker. Selection and Restore must
    /// distinguish an incomplete enumeration from a genuinely absent target.
    static var sources: [InputSource] { selectableSources() ?? [] }

    static func selectableSources() -> [InputSource]? {
        guard let inputSourceList = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource]
        else { return nil }

        guard let keyboards = selectableKeyboards(in: inputSourceList, properties: {
            ($0.category, $0.isEnabled, $0.isSelectable)
        }) else { return nil }
        let sources = keyboards.map { InputSource(tisInputSource: $0) }
        guard !sources.isEmpty, sources.allSatisfy(\.isIdentified) else { return nil }
        return deduplicatedByPersistentIdentifier(sources)
    }

    static func selectableKeyboards<Source>(
        in sources: [Source],
        properties: (Source) -> (category: String?, enabled: Bool?, selectable: Bool?)
    ) -> [Source]? {
        var keyboards: [Source] = []
        for source in sources {
            let flags = properties(source)
            guard let category = flags.category else { return nil }
            guard category == kTISCategoryKeyboardInputSource as String,
                  flags.enabled != false, flags.selectable != false else { continue }
            // A failed property read on just one keyboard is not evidence
            // that the user removed it from the enabled list.
            guard flags.enabled == true, flags.selectable == true else { return nil }
            keyboards.append(source)
        }
        return keyboards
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
