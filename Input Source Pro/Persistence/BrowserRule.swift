import Cocoa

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
        if type == .urlRegex, let value,
           value.utf8.prefix(maximumRegexPatternBytes + 1).count > maximumRegexPatternBytes {
            // A legacy oversized rule is unresolved, not a proven non-match.
            // Do not silently select a lower-priority rule.
            return .failed
        }
        guard let value = try? validatedValue(type: type, value: value) else { return .notMatched }
        switch type {
        case .domainSuffix:
            guard let host = normalizedDomain(url.host) else { return .notMatched }
            return host == value || host.hasSuffix(".\(value)") ? .matched : .notMatched
        case .domain:
            guard let host = normalizedDomain(url.host) else { return .notMatched }
            return host == value ? .matched : .notMatched
        case .urlRegex:
            if let regex = try? regularExpression(for: value) {
                return regex.boundedMatch(url.absoluteString, deadline: deadline, now: now)
            }
            return .notMatched
        }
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
        if domain.utf8.allSatisfy({ $0 < 0x80 }) { return domain }
        // Foundation exposes an internationalized URL host in ASCII (IDNA).
        // Canonicalize saved Unicode matchers the same way without rewriting them.
        var components = URLComponents()
        components.scheme = "https"
        components.host = domain
        return components.url?.host?.lowercased()
    }
}

extension BrowserRule {
    var keyboardRestoreStrategy: KeyboardRestoreStrategy? {
        guard let rawValue = keyboardRestoreStrategyRaw
        else { return nil }

        return KeyboardRestoreStrategy(rawValue: rawValue)
    }
}
