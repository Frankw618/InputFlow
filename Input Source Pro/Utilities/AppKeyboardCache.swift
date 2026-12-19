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
    }

    private var entries: [String: Entry] = [:]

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
        entries[key] = Entry(context: context, inputSourceID: inputSourceID)
    }

    func retrieve(_ kind: AppKind) -> InputSource? {
        guard let key = kind.getId() else { return nil }
        return InputSource.resolvePersistedIdentifier(sourceID(for: key))
    }

    func sourceID(for key: String) -> String? { entries[key]?.inputSourceID }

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

    func clear() { entries.removeAll() }

    func remove(byBundleId bundleID: String) {
        entries = entries.filter { $0.value.context.bundleID != bundleID }
    }
}
