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

    func prune(keeping predicate: (String, Context) -> Bool) {
        entries = entries.filter { predicate($0.key, $0.value.context) }
    }

    func clear() { entries.removeAll() }

    func remove(byBundleId bundleID: String) {
        entries = entries.filter {
            $0.key != bundleID && !$0.key.hasPrefix(bundleID + "_")
        }
    }
}
