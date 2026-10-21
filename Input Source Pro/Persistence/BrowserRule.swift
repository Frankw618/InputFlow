import Cocoa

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

    func validate(url: URL) -> Bool {
        guard let type = BrowserRuleType(rawValue: typeValue) else { return false }
        return Self.validate(type: type, url: url, value: value)
    }

    func id() -> String {
        return "\(type.name)_\(value ?? "")_\(createdAt?.timeIntervalSince1970 ?? 0)"
    }
}

extension BrowserRule {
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
        return ordered(rules).first { !$0.disabled && $0.validate(url: url) }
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
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RuleValidationError.emptyPattern
            }
            do { _ = try NSRegularExpression(pattern: value, options: .caseInsensitive) }
            catch { throw RuleValidationError.invalidRegex }
            return value
        }
    }

    static func validate(type: BrowserRuleType, url: URL, value: String?) -> Bool {
        guard let value = try? validatedValue(type: type, value: value) else { return false }
        switch type {
        case .domainSuffix:
            guard let suffix = normalizedDomain(value),
                  let host = normalizedDomain(url.host)
            else { return false }

            return host == suffix || host.hasSuffix(".\(suffix)")
        case .domain:
            guard let domain = normalizedDomain(value),
                  let host = normalizedDomain(url.host)
            else { return false }

            return host == domain
        case .urlRegex:
            if let regex = try? NSRegularExpression(pattern: value, options: .caseInsensitive) {
                return regex.matches(url.absoluteString)
            }
            return false
        }
    }

    private static func normalizedDomain(_ value: String?) -> String? {
        let domain = value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()

        guard let domain, !domain.isEmpty else { return nil }
        return domain
    }
}

extension BrowserRule {
    var keyboardRestoreStrategy: KeyboardRestoreStrategy? {
        guard let rawValue = keyboardRestoreStrategyRaw
        else { return nil }

        return KeyboardRestoreStrategy(rawValue: rawValue)
    }
}
