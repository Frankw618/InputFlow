import CoreData
import Foundation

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
        case resourceLimit

        var canRetry: Bool {
            switch self {
            case .timedOut, .unavailable: return true
            case .matched, .noMatch, .resourceLimit: return false
            }
        }

        var rule: BrowserRule? {
            guard case let .matched(rule) = self else { return nil }
            return rule
        }

        var isComplete: Bool {
            switch self {
            case .matched, .noMatch: return true
            case .timedOut, .unavailable, .resourceLimit: return false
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
            case .failed: return .resourceLimit
            }
        }
        return .noMatch
    }
}

extension BrowserRule {
    var keyboardRestoreStrategy: KeyboardRestoreStrategy? {
        guard let rawValue = keyboardRestoreStrategyRaw
        else { return nil }

        return KeyboardRestoreStrategy(rawValue: rawValue)
    }
}
