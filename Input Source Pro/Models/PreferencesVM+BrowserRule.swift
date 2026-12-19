import AppKit
import AXSwift
import CoreData
import Foundation

extension PreferencesVM {
    @discardableResult
    func addBrowserRule(
        type: BrowserRuleType,
        value: String,
        sample: String,
        inputSourceId: String,
        keyboardRestoreStrategy: KeyboardRestoreStrategy?
    ) -> Bool {
        saveContext {
            let normalized = try RuleStore.validateUniqueBrowserRule(type: type, value: value, in: self.container.viewContext)
            let rule = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: self.container.viewContext) as! BrowserRule
            rule.createdAt = Date()
            rule.type = type
            rule.value = normalized
            rule.sample = sample
            rule.inputSourceId = inputSourceId
            rule.keyboardRestoreStrategyRaw = keyboardRestoreStrategy?.rawValue
            rule.disabled = false
        }
    }

    @discardableResult
    func deleteBrowserRules(_ rules: Set<BrowserRule>) -> Bool {
        saveContext { rules.forEach { self.container.viewContext.delete($0) } }
    }

    @discardableResult
    func updateBrowserRule(
        _ rule: BrowserRule,
        type: BrowserRuleType,
        value: String,
        sample: String,
        inputSourceId: String,
        keyboardRestoreStrategy: KeyboardRestoreStrategy?
    ) -> Bool {
        saveContext {
            let normalized = try RuleStore.validateUniqueBrowserRule(type: type, value: value, excluding: rule, in: self.container.viewContext)
            rule.type = type
            rule.value = normalized
            rule.sample = sample
            rule.inputSourceId = inputSourceId
            rule.keyboardRestoreStrategyRaw = keyboardRestoreStrategy?.rawValue
        }
    }

    @discardableResult
    func toggleBrowserRule(_ rule: BrowserRule) -> Bool {
        saveContext {
            if rule.disabled {
                guard let type = BrowserRuleType(rawValue: rule.typeValue) else { throw RuleValidationError.invalidRuleType }
                _ = try RuleStore.validateUniqueBrowserRule(type: type, value: rule.value ?? "", excluding: rule, in: self.container.viewContext)
            }
            rule.disabled.toggle()
        }
    }

    @discardableResult
    func setBrowserInputSource(_ inputSourceId: String, for url: URL) -> Bool {
        saveContext {
            try RuleStore.updateBrowserInputSource(inputSourceId, for: url, in: self.container.viewContext)
        }
    }

    func getBrowserRule(url: URL) -> BrowserRule? {
        getBrowserRuleResult(url: url).rule
    }

    func getBrowserRuleResult(url: URL) -> BrowserRule.LookupResult {
        let request = BrowserRule.fetchRequest()
        request.sortDescriptors = BrowserRule.sortDescriptors
        do { return BrowserRule.lookup(matching: url, inPriorityOrder: try container.viewContext.fetch(request)) }
        catch {
            print("getBrowserRule(url) error: \(error.localizedDescription)")
            return .unavailable
        }
    }
}

extension PreferencesVM {
    func isBrowserAndEnabled(_ app: NSRunningApplication) -> Bool {
        guard let browser = NSApplication.getBrowser(app)
        else { return false }

        return isBrowserEnabled(browser)
    }

    func isBrowserEnabled(_ browser: Browser) -> Bool {
        browser.isEnabled(in: preferences)
    }

    func getBrowserInfo(app: NSRunningApplication) -> (url: URL, rule: BrowserRule?)? {
        guard let url = getBrowserURL(app.bundleIdentifier, application: Application(app)) else { return nil }

        return (url, getBrowserRule(url: url))
    }
}
