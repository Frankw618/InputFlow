import CoreData
import Darwin
import Foundation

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

    static func match(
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
