import Cocoa
import Combine
import Darwin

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
/// retained-entry guarantee. Compiling is serialized with cache admission.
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
        defer { lock.unlock() }
        if let cached = values[pattern] { return cached }
        let expression = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        if values.count == capacity {
            values.removeValue(forKey: insertionOrder.removeFirst())
        }
        values[pattern] = expression
        insertionOrder.append(pattern)
        return expression
    }
}

enum BrowserRuleType: Int32, CaseIterable {
    case domainSuffix = 0
    case domain = 1
    case urlRegex = 2

    var name: String {
        switch self {
        case .domainSuffix:
            return "DOMAIN-SUFFIX"
        case .domain:
            return "DOMAIN"
        case .urlRegex:
            return "URL-REGEX"
        }
    }

    var explanation: String {
        return "\(name) Explanation".i18n()
    }
}

extension BrowserRule {
    @MainActor
    final class LookupSnapshot {
        enum Result {
            case matched(NSManagedObjectID), noMatch, timedOut, unavailable
        }

        private struct Entry {
            let objectID: NSManagedObjectID
            let type: BrowserRuleType?
            let value: String?
            var matcher: PreparedMatcher?
        }
        private var entries: [Entry]

        init(inPriorityOrder rules: [BrowserRule]) {
            entries = rules.filter { !$0.disabled }.map {
                Entry(objectID: $0.objectID, type: BrowserRuleType(rawValue: $0.typeValue), value: $0.value)
            }
        }

        func lookup(
            matching url: URL,
            now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        ) -> Result {
            let deadline = now() + 0.05
            let host = normalizedDomain(url.host)
            let hostIsIPAddress = host.map(isIPAddress) ?? false
            for index in entries.indices {
                guard now() < deadline else { return .timedOut }
                // Prepare only visited rules within the shared lookup budget.
                // A large store must not normalize all its rules before the
                // first, high-priority match can be returned.
                let matcher = entries[index].matcher ?? PreparedMatcher(type: entries[index].type, value: entries[index].value)
                entries[index].matcher = matcher
                switch matcher.match(url: url, host: host, hostIsIPAddress: hostIsIPAddress,
                                     deadline: deadline, now: now) {
                case .matched: return .matched(entries[index].objectID)
                case .notMatched: continue
                case .timedOut: return .timedOut
                case .failed: return .unavailable
                }
            }
            return .noMatch
        }
    }

    private enum PreparedMatcher {
        case domain(String, includesSubdomains: Bool)
        case regex(String)
        case invalid
        case unavailable

        init(type: BrowserRuleType?, value: String?) {
            guard let type else { self = .invalid; return }
            if type == .urlRegex {
                guard let value else { self = .invalid; return }
                guard value.utf8.prefix(maximumRegexPatternBytes + 1).count <= maximumRegexPatternBytes else {
                    self = .unavailable; return
                }
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self = .invalid; return
                }
                // Compile lazily under the existing lookup budget and bounded
                // shared cache instead of compiling every rule when fetching.
                self = .regex(value)
            } else if let normalized = try? validatedValue(type: type, value: value) {
                self = .domain(normalized, includesSubdomains: type == .domainSuffix && !isIPAddress(normalized))
            } else {
                self = .invalid
            }
        }

        func match(
            url: URL, host: String?, hostIsIPAddress: Bool,
            deadline: TimeInterval, now: () -> TimeInterval
        ) -> NSRegularExpression.BoundedMatchResult {
            switch self {
            case let .domain(value, includesSubdomains):
                guard let host else { return .notMatched }
                return host == value || (includesSubdomains && !hostIsIPAddress && host.hasSuffix(".\(value)"))
                    ? .matched : .notMatched
            case let .regex(pattern):
                guard let regex = try? regularExpression(for: pattern) else { return .notMatched }
                return regex.boundedMatch(url.absoluteString, deadline: deadline, now: now)
            case .invalid: return .notMatched
            case .unavailable: return .failed
            }
        }
    }

    static let maximumRegexPatternBytes = 16 * 1024

    @MainActor
    var forcedKeyboard: InputSource? {
        return InputSource.resolvePersistedIdentifier(inputSourceId)
    }

    var type: BrowserRuleType {
        get {
            return BrowserRuleType(rawValue: typeValue) ?? .domainSuffix
        }

        set {
            typeValue = newValue.rawValue
        }
    }

    func validate(url: URL) -> Bool {
        guard let type = BrowserRuleType(rawValue: typeValue) else { return false }
        return Self.validate(type: type, url: url, value: value)
    }

    func id() -> String {
        return "\(type.name)_\(value ?? "")_\(createdAt?.timeIntervalSince1970 ?? 0)"
    }
}

extension BrowserRule {
    enum LookupResult {
        case matched(BrowserRule)
        case noMatch
        case timedOut
        case unavailable

        var rule: BrowserRule? {
            guard case let .matched(rule) = self else { return nil }
            return rule
        }

        var isComplete: Bool {
            switch self {
            case .matched, .noMatch: return true
            case .timedOut, .unavailable: return false
            }
        }
    }

    /// The same first-match order is used by the list, runtime and backups.
    static var sortDescriptors: [NSSortDescriptor] {
        [
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "typeValue", ascending: true),
            NSSortDescriptor(key: "value", ascending: true),
            NSSortDescriptor(key: "inputSourceId", ascending: true),
            NSSortDescriptor(key: "keyboardRestoreStrategyRaw", ascending: true),
            NSSortDescriptor(key: "sample", ascending: true),
            NSSortDescriptor(key: "disabled", ascending: true),
        ]
    }

    static func ordered(_ rules: [BrowserRule]) -> [BrowserRule] {
        let descriptors = sortDescriptors
        return rules.sorted { lhs, rhs in
            for descriptor in descriptors {
                let comparison = descriptor.compare(lhs, to: rhs)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            }
            return false
        }
    }

    static func firstEnabledRule(matching url: URL, in rules: [BrowserRule]) -> BrowserRule? {
        firstEnabledRule(matching: url, inPriorityOrder: ordered(rules))
    }

    /// Use when the fetch already applies sortDescriptors.
    static func firstEnabledRule(
        matching url: URL,
        inPriorityOrder rules: [BrowserRule],
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> BrowserRule? {
        lookup(matching: url, inPriorityOrder: rules, now: now).rule
    }

    static func lookup(
        matching url: URL,
        inPriorityOrder rules: [BrowserRule],
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> LookupResult {
        let deadline = now() + 0.05
        for rule in rules where !rule.disabled {
            guard now() < deadline else { return .timedOut }
            guard let type = BrowserRuleType(rawValue: rule.typeValue) else { continue }
            switch match(type: type, url: url, value: rule.value, deadline: deadline, now: now) {
            case .matched: return .matched(rule)
            case .notMatched: continue
            // Do not jump past an unresolved higher-priority rule to a lower one.
            case .timedOut: return .timedOut
            case .failed: return .unavailable
            }
        }
        return .noMatch
    }

    static func validatedValue(type: BrowserRuleType, value: String?) throws -> String {
        switch type {
        case .domain, .domainSuffix:
            guard let domain = normalizedDomain(value), domain.utf8.count <= 253 else {
                throw RuleValidationError.invalidDomain
            }
            if isIPAddress(domain) { return domain }
            let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
            guard labels.allSatisfy({ label in
                !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                    label.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
            }) else { throw RuleValidationError.invalidDomain }
            return domain
        case .urlRegex:
            guard let value else {
                throw RuleValidationError.emptyPattern
            }
            guard value.utf8.prefix(maximumRegexPatternBytes + 1).count <= maximumRegexPatternBytes else {
                throw RuleValidationError.regexTooLong
            }
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RuleValidationError.emptyPattern
            }
            do { _ = try regularExpression(for: value) }
            catch { throw RuleValidationError.invalidRegex }
            return value
        }
    }

    static func validate(type: BrowserRuleType, url: URL, value: String?) -> Bool {
        match(type: type, url: url, value: value, deadline: .infinity,
              now: { ProcessInfo.processInfo.systemUptime }) == .matched
    }

    private static func match(
        type: BrowserRuleType,
        url: URL,
        value: String?,
        deadline: TimeInterval,
        now: () -> TimeInterval
    ) -> NSRegularExpression.BoundedMatchResult {
        let host = normalizedDomain(url.host)
        return PreparedMatcher(type: type, value: value)
            .match(url: url, host: host, hostIsIPAddress: host.map(isIPAddress) ?? false,
                   deadline: deadline, now: now)
    }

    // URL observations repeatedly evaluate the same rules. Keep compilation
    // bounded and key by the complete pattern so edits take effect immediately.
    private static let regularExpressions = BoundedRegularExpressionCache()

    private static func regularExpression(for pattern: String) throws -> NSRegularExpression {
        try regularExpressions.expression(for: pattern)
    }

    private static func normalizedDomain(_ value: String?) -> String? {
        let domain = value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()

        guard let domain, !domain.isEmpty else { return nil }
        if let address = canonicalIPAddress(domain) { return address }
        if domain.utf8.allSatisfy({ $0 < 0x80 }) { return domain }
        // Foundation exposes an internationalized URL host in ASCII (IDNA).
        // Canonicalize saved Unicode matchers the same way without rewriting them.
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain
        return components.url?.host?.lowercased()
    }

    private static func isIPAddress(_ value: String) -> Bool {
        canonicalIPAddress(value) != nil
    }

    private static func canonicalIPAddress(_ value: String) -> String? {
        let unwrapped = value.hasPrefix("[") && value.hasSuffix("]") ? String(value.dropFirst().dropLast()) : value
        var ipv6 = in6_addr()
        if unwrapped.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &ipv6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            return String(cString: buffer)
        }
        var ipv4 = in_addr()
        guard unwrapped == value, value.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }
}

extension BrowserRule {
    var keyboardRestoreStrategy: KeyboardRestoreStrategy? {
        guard let rawValue = keyboardRestoreStrategyRaw
        else { return nil }

        return KeyboardRestoreStrategy(rawValue: rawValue)
    }
}
