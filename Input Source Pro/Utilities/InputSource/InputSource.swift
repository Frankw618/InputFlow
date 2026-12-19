import Carbon
import Cocoa
import CryptoKit

@MainActor
class InputSource {
    private static let persistentIdentifierSeparator = "::"

    static let logger = ISPLogger(
        category: "🤖 " + String(describing: InputSource.self),
        disabled: true
    )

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

    // Unchanged reconciliation samples do not need icon decoding or copies.
    private(set) lazy var icon: NSImage? = { () -> NSImage? in
        if let imgName = Self.iconMap[String(self.tisInputSource.id.sha256().prefix(8))],
           let image = NSImage(named: imgName)
        {
            return image.markTemplateIfGrayScaleOrPdf()
        }

        guard let imageURL = self.tisInputSource.iconImageURL else {
            if #available(macOS 11.0, *) {
                return nil
            } else {
                if let iconRef = self.tisInputSource.iconRef {
                    return NSImage(iconRef: iconRef).markTemplateIfGrayScaleOrPdf()
                } else {
                    return nil
                }
            }
        }

        for url in [imageURL.retinaImageURL, imageURL.tiffImageURL, imageURL] {
            if let image = NSImage(contentsOf: url) {
                return image.markTemplateIfGrayScaleOrPdf(url: url)
            }
        }

        if let baseURL = imageURL.baseURL,
           baseURL.lastPathComponent.hasSuffix(".app")
        {
            return NSWorkspace.shared.icon(forFile: baseURL.relativePath)
        }

        return nil
    }()

    init(tisInputSource: TISInputSource) {
        self.tisInputSource = tisInputSource
    }

    @discardableResult
    func select(
        authorizeSelection: (() -> Bool)? = nil,
        onSelectionAttempt: () -> Void = {}
    ) -> Bool {
        return InputSourceSwitcher.switchToInputSource(
            self, authorizeSelection: authorizeSelection, onSelectionAttempt: onSelectionAttempt
        )
    }

    private var normalizedInputModeID: String? {
        guard let inputModeID, !inputModeID.isEmpty else { return nil }
        return inputModeID
    }
}

extension InputSource: @preconcurrency Equatable {
    static func == (lhs: InputSource, rhs: InputSource) -> Bool {
        return lhs.persistentIdentifier == rhs.persistentIdentifier
    }
}

extension InputSource {
    private static var cancelBag = CancelBag()

    @MainActor
    static func getCurrentInputSource() -> InputSource {
        return InputSource(tisInputSource: TISCopyCurrentKeyboardInputSource().takeRetainedValue())
    }

    static func resolvePersistedIdentifier(_ persistedIdentifier: String?) -> InputSource? {
        guard let persistedIdentifier, !persistedIdentifier.isEmpty else { return nil }

        let sources = Self.sources
        return resolvePersistedIdentifier(persistedIdentifier, in: sources)
    }

    static func resolvePersistedIdentifiers(
        _ persistedIdentifiers: [String],
        expandingLegacySourceIDs: Bool = false
    ) -> [InputSource] {
        let sources = Self.sources
        var result: [InputSource] = []
        var seen = Set<String>()

        for persistedIdentifier in persistedIdentifiers where !persistedIdentifier.isEmpty {
            let matches: [InputSource]
            let (_, inputModeID) = splitPersistedIdentifier(persistedIdentifier)

            if expandingLegacySourceIDs, inputModeID == nil {
                let legacyMatches = sources.filter { $0.id == persistedIdentifier }
                matches = legacyMatches.isEmpty
                    ? resolvePersistedIdentifier(persistedIdentifier, in: sources).map { [$0] } ?? []
                    : legacyMatches
            } else {
                matches = resolvePersistedIdentifier(persistedIdentifier, in: sources).map { [$0] } ?? []
            }

            for match in matches where seen.insert(match.persistentIdentifier).inserted {
                result.append(match)
            }
        }

        return result
    }

    static func hasModeAwareIdentifier(_ persistedIdentifier: String) -> Bool {
        return splitPersistedIdentifier(persistedIdentifier).inputModeID != nil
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
        let (sourceID, inputModeID) = splitPersistedIdentifier(persistedIdentifier)

        if let inputModeID {
            // A complete saved identity must not silently move to a different
            // provider if its original input method is unavailable.
            return identifiers.firstIndex { $0.sourceID == sourceID && $0.inputModeID == inputModeID }
        }

        if let legacySourceIDMatch = identifiers.firstIndex(where: { $0.sourceID == sourceID }) {
            return legacySourceIDMatch
        }

        // Old backups contained only a source ID or only a mode ID.
        return identifiers.firstIndex { $0.inputModeID == persistedIdentifier }
    }
}

extension InputSource {
    static var sources: [InputSource] {
        let inputSourceNSArray = TISCreateInputSourceList(nil, false).takeRetainedValue() as NSArray
        let inputSourceList = inputSourceNSArray as! [TISInputSource]

        let selectableSources = inputSourceList
            .filter { $0.category == TISInputSource.Category.keyboardInputSource && $0.isSelectable }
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

    private static func splitPersistedIdentifier(_ persistedIdentifier: String) -> (sourceID: String, inputModeID: String?) {
        let components = persistedIdentifier.components(separatedBy: persistentIdentifierSeparator)

        guard components.count >= 2 else {
            return (persistedIdentifier, nil)
        }

        let sourceID = components[0]
        let inputModeID = components.dropFirst().joined(separator: persistentIdentifierSeparator)
        return (sourceID, inputModeID.isEmpty ? nil : inputModeID)
    }
}

private extension URL {
    var retinaImageURL: URL {
        var components = pathComponents
        let filename: String = components.removeLast()
        let ext: String = pathExtension
        let retinaFilename = filename.replacingOccurrences(of: "." + ext, with: "@2x." + ext)
        return NSURL.fileURL(withPathComponents: components + [retinaFilename])!
    }

    var tiffImageURL: URL {
        return deletingPathExtension().appendingPathExtension("tiff")
    }
}

extension InputSource: @preconcurrency CustomStringConvertible {
    var description: String {
        persistentIdentifier
    }
}
