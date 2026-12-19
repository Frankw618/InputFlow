import Cocoa
import Combine

/// A committed-store snapshot keeps matcher values and permanent IDs, never
/// managed objects that could outlive a replacement or context reset.
@MainActor
final class BrowserRuleLookupCache {
    private weak var context: NSManagedObjectContext?
    private var snapshot: BrowserRule.LookupSnapshot?
    private var changes: AnyCancellable?
    private(set) var snapshotBuildCount = 0

    init(context: NSManagedObjectContext) {
        self.context = context
        changes = NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange, object: context
        ).sink { [weak self] notification in
            let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey,
                        NSRefreshedObjectsKey, NSInvalidatedObjectsKey]
            if notification.userInfo?[NSInvalidatedAllObjectsKey] != nil || keys.contains(where: {
                (notification.userInfo?[$0] as? Set<NSManagedObject>)?.contains(where: { $0 is BrowserRule }) == true
            }) {
                self?.invalidate()
            }
        }
    }

    func invalidate() { snapshot = nil }

    func lookup(
        matching url: URL,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> BrowserRule.LookupResult {
        guard let context, !context.hasChanges else {
            // Never publish or retain a match from a transaction in progress.
            invalidate()
            return .unavailable
        }
        do {
            if snapshot == nil {
                let request = BrowserRule.fetchRequest()
                request.sortDescriptors = BrowserRule.sortDescriptors
                snapshot = BrowserRule.LookupSnapshot(inPriorityOrder: try context.fetch(request))
                snapshotBuildCount += 1
            }
            guard let snapshot else { return .unavailable }
            switch snapshot.lookup(matching: url, now: now) {
            case let .matched(objectID):
                guard let rule = try context.existingObject(with: objectID) as? BrowserRule,
                      rule.managedObjectContext === context, !rule.isDeleted else {
                    invalidate()
                    return .unavailable
                }
                return .matched(rule)
            case .noMatch: return .noMatch
            case .timedOut: return .timedOut
            case .unavailable: return .unavailable
            }
        } catch {
            invalidate()
            return .unavailable
        }
    }
}

/// A hard entry limit; NSCache countLimit is an eviction hint rather than a
/// retained-entry guarantee. Compiling on a background import must not hold the lock.
final class BoundedRegularExpressionCache {
    private let lock = NSLock()
    private let capacity: Int
    private var values: [String: NSRegularExpression] = [:]
    private var insertionOrder: [String] = []

    init(capacity: Int = 128) { self.capacity = min(128, max(1, capacity)) }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return values.count
    }

    func expression(for pattern: String) throws -> NSRegularExpression {
        guard pattern.utf8.prefix(BrowserRule.maximumRegexPatternBytes + 1).count <= BrowserRule.maximumRegexPatternBytes else {
            throw RuleValidationError.regexTooLong
        }
        lock.lock()
        let existing = values[pattern]
        lock.unlock()
        if let existing { return existing }
        let expression = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        lock.lock()
        defer { lock.unlock() }
        if let cached = values[pattern] { return cached }
        if values.count == capacity {
            values.removeValue(forKey: insertionOrder.removeFirst())
        }
        values[pattern] = expression
        insertionOrder.append(pattern)
        return expression
    }
}
