import CoreData
import Foundation

enum RuleValidationError: LocalizedError {
    case invalidDomain
    case emptyPattern
    case invalidRegex
    case regexTooLong
    case browserRuleMatchingTimedOut
    case invalidRuleType
    case duplicateBrowserRule
    case duplicateApplicationRule
    case invalidApplicationRule
    case invalidRestoreStrategy
    case pendingChanges

    var errorDescription: String? {
        switch self {
        case .invalidDomain: return "Enter a valid domain without a scheme, path, or port.".i18n()
        case .emptyPattern: return "Enter a nonempty URL pattern.".i18n()
        case .invalidRegex: return "The URL regular expression is invalid.".i18n()
        case .regexTooLong: return "The URL regular expression exceeds the 16 KiB limit.".i18n()
        case .browserRuleMatchingTimedOut: return "Website rule matching took too long. Simplify the URL regular expression and try again.".i18n()
        case .invalidRuleType: return "The backup contains an unsupported browser rule type.".i18n()
        case .duplicateBrowserRule: return "A browser rule with this match already exists. Edit the existing rule instead.".i18n()
        case .duplicateApplicationRule: return "The backup contains duplicate rules for the same application.".i18n()
        case .invalidApplicationRule: return "An application rule is missing its identifier, name, date, or file location.".i18n()
        case .invalidRestoreStrategy: return "The backup contains an unsupported input source restore strategy.".i18n()
        case .pendingChanges: return "Finish the pending rule changes before starting another operation.".i18n()
        }
    }
}

/// All interactive rule writes use one save boundary and roll back as a unit.
/// This type has no application lifecycle or preference-store dependencies.
@MainActor
enum RuleStore {
    /// Call inside performChanges so a failed write cannot change the live rule.
    static func updateBrowserInputSource(
        _ inputSourceID: String,
        for url: URL,
        in context: NSManagedObjectContext,
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) throws {
        let request = BrowserRule.fetchRequest()
        request.sortDescriptors = BrowserRule.sortDescriptors
        let rules = try context.fetch(request)
        switch BrowserRule.lookup(matching: url, inPriorityOrder: rules, now: now) {
        case let .matched(matched):
            matched.inputSourceId = inputSourceID
            return
        case .noMatch: break
        case .timedOut: throw RuleValidationError.browserRuleMatchingTimedOut
        case .unavailable, .resourceLimit: throw CocoaError(.fileReadUnknown)
        }
        let host = try BrowserRule.validatedValue(type: .domain, value: url.host)
        if let existing = rules.first(where: {
            $0.type == .domain && (try? BrowserRule.validatedValue(type: .domain, value: $0.value)) == host
        }) {
            existing.inputSourceId = inputSourceID
            existing.disabled = false
        } else {
            let rule = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
            rule.createdAt = Date()
            rule.type = .domain
            rule.value = host
            rule.sample = BrowserRuleSample.origin(of: url)
            rule.inputSourceId = inputSourceID
            rule.disabled = false
        }
    }

    @discardableResult
    static func performChanges(
        in context: NSManagedObjectContext,
        _ change: () throws -> Void
    ) throws -> Bool {
        guard !context.hasChanges else { throw RuleValidationError.pendingChanges }
        do {
            try change()
            // Core Data marks an object updated even when its setter receives
            // the existing value. Such an operation is not a new rule revision.
            let didChangeRules = !context.insertedObjects.isEmpty || !context.deletedObjects.isEmpty ||
                context.updatedObjects.contains { !$0.changedValues().isEmpty }
            try context.save()
            return didChangeRules
        } catch {
            context.rollback()
            throw error
        }
    }

    static func validateUniqueBrowserRule(
        type: BrowserRuleType,
        value: String,
        excluding excluded: BrowserRule? = nil,
        in context: NSManagedObjectContext
    ) throws -> String {
        let normalized = try BrowserRule.validatedValue(type: type, value: value)
        let existing = try context.fetch(BrowserRule.fetchRequest())
        if existing.contains(where: { rule in
            rule != excluded && rule.typeValue == type.rawValue &&
                (try? BrowserRule.validatedValue(type: type, value: rule.value)) == normalized
        }) {
            throw RuleValidationError.duplicateBrowserRule
        }
        return normalized
    }
}
