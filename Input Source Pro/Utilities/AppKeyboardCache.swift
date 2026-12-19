import AppKit

@MainActor
final class AppKeyboardCache {
    struct Context: Equatable {
        let bundleID: String
        let websiteURL: URL?
    }

    private struct Entry {
        let context: Context
        let inputSourceID: String
        var lastAccess: UInt64
    }

    private static let maximumCapacity = 512
    private static let maximumEntryBytes = 16 * 1024
    private let capacity: Int
    private var entries: [String: Entry] = [:]
    private var nextSequence: UInt64

    init(capacity: Int = 512, initialAccessSequence: UInt64 = 0) {
        self.capacity = min(max(0, capacity), Self.maximumCapacity)
        nextSequence = initialAccessSequence
    }

    func remove(_ kind: AppKind) {
        guard let key = kind.getId() else { return }
        entries.removeValue(forKey: key)
    }

    func save(_ kind: AppKind, keyboard: InputSource?) {
        guard let key = kind.getId(), let bundleID = kind.getApp().bundleId(),
              let keyboard else { return }
        save(key: key, context: Context(bundleID: bundleID, websiteURL: kind.getBrowserInfo()?.url),
             inputSourceID: keyboard.persistentIdentifier)
    }

    func save(key: String, context: Context, inputSourceID: String) {
        guard capacity > 0 else { return }
        // Count limits alone do not bound retained data: a tab URL can contain
        // an arbitrarily long query. Skip only its history, without truncating
        // the URL used for rule matching or retaining an older stale entry.
        var remaining = Self.maximumEntryBytes
        for value in [key, context.bundleID, context.websiteURL?.absoluteString ?? "", inputSourceID] {
            guard value.utf8.count <= remaining else {
                entries.removeValue(forKey: key)
                return
            }
            remaining -= value.utf8.count
        }
        let sequence = takeAccessSequence()
        entries[key] = Entry(context: context, inputSourceID: inputSourceID, lastAccess: sequence)
        if entries.count > capacity,
           let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
            entries.removeValue(forKey: oldest)
        }
    }

    func retrieve(_ kind: AppKind) -> InputSource? {
        guard let key = kind.getId() else { return nil }
        return InputSource.resolvePersistedIdentifier(sourceID(for: key))
    }

    func sourceID(for key: String) -> String? {
        guard var entry = entries[key] else { return nil }
        entry.lastAccess = takeAccessSequence()
        entries[key] = entry
        return entry.inputSourceID
    }

    private func takeAccessSequence() -> UInt64 {
        if nextSequence == .max {
            // Compact the at-most-512 live ranks before incrementing, preserving
            // LRU order without trapping or reversing it at integer rollover.
            let ordered = entries.sorted { $0.value.lastAccess < $1.value.lastAccess }
            for (index, item) in ordered.enumerated() {
                var entry = item.value
                entry.lastAccess = UInt64(index)
                entries[item.key] = entry
            }
            nextSequence = UInt64(entries.count)
        }
        defer { nextSequence += 1 }
        return nextSequence
    }

    /// Apply cheap application policy changes before any website lookup can
    /// exhaust its budget. Otherwise an unrelated slow website could leave
    /// ordinary history behind and resurrect it when Restore is re-enabled.
    func prune(
        maximumDuration: TimeInterval = 0.05,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        keepingApplications: (String, Context) -> Bool,
        keepingWebsites: (String, Context) -> Bool?
    ) {
        entries = entries.filter { key, entry in
            entry.context.websiteURL != nil || keepingApplications(key, entry.context)
        }
        prune(
            maximumDuration: maximumDuration,
            now: now,
            matching: { $0.websiteURL != nil },
            keeping: keepingWebsites
        )
    }

    /// Incomplete lookups and a best-effort pass deadline defer remaining
    /// decisions, preserving history without multiplying slow rule evaluations.
    func prune(
        maximumDuration: TimeInterval = 0.05,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        matching shouldEvaluate: (Context) -> Bool = { _ in true },
        keeping predicate: (String, Context) -> Bool?
    ) {
        let deadline = now() + max(0, maximumDuration)
        var canContinue = true
        entries = entries.filter { key, entry in
            guard shouldEvaluate(entry.context) else { return true }
            guard canContinue, now() < deadline else {
                canContinue = false
                return true
            }
            guard let keep = predicate(key, entry.context) else {
                canContinue = false
                return true
            }
            return keep
        }
    }

    func clear() {
        entries.removeAll()
        nextSequence = 0
    }

    func remove(byBundleId bundleID: String) {
        entries = entries.filter { $0.value.context.bundleID != bundleID }
    }
}
