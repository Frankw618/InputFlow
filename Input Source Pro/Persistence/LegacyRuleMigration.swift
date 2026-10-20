import CoreData
import Foundation

enum InputFlowStorage {
    static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("InputFlow", isDirectory: true)
    }

    static var storeURL: URL {
        directoryURL.appendingPathComponent("Main.sqlite")
    }

    static var legacyStoreURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Input Source Pro", isDirectory: true)
            .appendingPathComponent("Main.sqlite")
    }

    static func loadStore(in container: NSPersistentContainer) throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let description = NSPersistentStoreDescription(url: storeURL)
        description.shouldAddStoreAsynchronously = false
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
    }
}

/// Copies supported rule fields once. The source store is opened read-only;
/// preferences, shortcuts, indicator settings and retired records are never read.
@MainActor
enum LegacyRuleMigration {
    enum Result: Equatable {
        case alreadyCompleted
        case destinationHasRules
        case noLegacyStore
        case migrated(appRules: Int, browserRules: Int)
    }

    static let completedKey = "didMigrateInputSourceProRules"

    static func migrateIfNeeded(
        into destination: NSManagedObjectContext,
        legacyStoreURL: URL = InputFlowStorage.legacyStoreURL,
        defaults: UserDefaults = .standard
    ) throws -> Result {
        if defaults.bool(forKey: completedKey) { return .alreadyCompleted }
        let markCompleted = { defaults.set(true, forKey: completedKey) }
        if try preserveExistingRules(in: destination, markCompleted: markCompleted) {
            return .destinationHasRules
        }
        guard FileManager.default.fileExists(atPath: legacyStoreURL.path) else {
            return .noLegacyStore
        }
        guard let model = destination.persistentStoreCoordinator?.managedObjectModel else {
            throw CocoaError(.persistentStoreOperation)
        }

        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType,
            configurationName: nil,
            at: legacyStoreURL,
            options: [
                NSReadOnlyPersistentStoreOption: true,
                NSMigratePersistentStoresAutomaticallyOption: false,
                NSInferMappingModelAutomaticallyOption: false,
            ]
        )
        defer { try? coordinator.remove(store) }
        let source = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        source.persistentStoreCoordinator = coordinator
        return try copyRules(from: source, into: destination, markCompleted: markCompleted)
    }

    static func copyRules(
        from source: NSManagedObjectContext,
        into destination: NSManagedObjectContext,
        markCompleted: () -> Void
    ) throws -> Result {
        if try preserveExistingRules(in: destination, markCompleted: markCompleted) {
            return .destinationHasRules
        }

        let appRequest = AppRule.fetchRequest()
        appRequest.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "bundleId", ascending: true),
        ]
        let browserRequest = BrowserRule.fetchRequest()
        browserRequest.sortDescriptors = [
            NSSortDescriptor(key: "createdAt", ascending: true),
            NSSortDescriptor(key: "value", ascending: true),
        ]
        let appRules = try source.fetch(appRequest).map(SettingsBackupAppRule.init)
        let browserRules = try source.fetch(browserRequest).map(SettingsBackupBrowserRule.init)

        do {
            appRules.forEach { $0.insert(in: destination) }
            browserRules.forEach { $0.insert(in: destination) }
            try destination.save()
        } catch {
            destination.rollback()
            throw error
        }
        markCompleted()
        return .migrated(appRules: appRules.count, browserRules: browserRules.count)
    }

    private static func preserveExistingRules(
        in context: NSManagedObjectContext,
        markCompleted: () -> Void
    ) throws -> Bool {
        let appCount = try context.count(for: AppRule.fetchRequest())
        let browserCount = try context.count(for: BrowserRule.fetchRequest())
        guard appCount > 0 || browserCount > 0 else { return false }
        // Commit successfully before recording the one-time decision. This also
        // prevents old rules reappearing after the user later deletes every rule.
        try context.save()
        markCompleted()
        return true
    }
}
