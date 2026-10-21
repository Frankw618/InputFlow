import AppKit
import CoreData
import Foundation

extension PreferencesVM {
    @discardableResult
    func addAppCustomization(_ app: NSRunningApplication) -> AppRule? {
        guard let url = app.bundleURL ?? app.executableURL, let bundleId = app.bundleId() else { return nil }
        return addAppCustomization(url, bundleId: bundleId)
    }

    func addAppCustomization(_ url: URL, bundleId: String) -> AppRule? {
        addAppCustomizations([(url, bundleId)])?.first
    }

    func addAppCustomizations(_ applications: [(URL, String)]) -> [AppRule]? {
        var result: [AppRule] = []
        guard saveContext({
            for (url, bundleId) in applications {
                result.append(try self.findOrInsertAppRule(url: url, bundleId: bundleId))
            }
        }) else { return nil }
        return result
    }

    private func findOrInsertAppRule(url: URL, bundleId: String) throws -> AppRule {
        guard !bundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, url.isFileURL else {
            throw RuleValidationError.invalidApplicationRule
        }
        if let existing = try AppRule.matching(bundleId: bundleId, in: container.viewContext) { return existing }
        let rule = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: container.viewContext) as! AppRule
        rule.createdAt = Date()
        rule.url = url
        rule.bundleId = bundleId
        rule.bundleName = FileManager.default.displayName(atPath: url.path)
        return rule
    }

    @discardableResult
    func removeAppCustomizations(_ rules: Set<AppRule>) -> Bool {
        saveContext { rules.forEach { self.container.viewContext.delete($0) } }
    }

    @discardableResult
    func setForceKeyboard(_ rules: Set<AppRule>, _ inputSourceId: String?) -> Bool {
        saveContext { rules.forEach { $0.inputSourceId = inputSourceId } }
    }

    @discardableResult
    func setForceKeyboard(for app: NSRunningApplication, _ inputSourceId: String?) -> Bool {
        guard let url = app.bundleURL ?? app.executableURL, let bundleId = app.bundleId() else { return false }
        return saveContext {
            let rule = try self.findOrInsertAppRule(url: url, bundleId: bundleId)
            rule.inputSourceId = inputSourceId
        }
    }

    @discardableResult
    func setDoRestoreKeyboard(_ rules: Set<AppRule>, _ value: Bool) -> Bool {
        saveContext { rules.forEach { $0.doRestoreKeyboard = value } }
    }

    @discardableResult
    func setDoNotRestoreKeyboard(_ rules: Set<AppRule>, _ value: Bool) -> Bool {
        saveContext { rules.forEach { $0.doNotRestoreKeyboard = value } }
    }

    func getAppCustomization(app: NSRunningApplication) -> AppRule? {
        getAppCustomization(bundleId: app.bundleId())
    }

    func getAppCustomization(bundleId: String?) -> AppRule? {
        guard let bundleId else { return nil }
        do { return try AppRule.matching(bundleId: bundleId, in: container.viewContext) }
        catch {
            print("getAppCustomization(bundleId) error: \(error.localizedDescription)")
            return nil
        }
    }
}
