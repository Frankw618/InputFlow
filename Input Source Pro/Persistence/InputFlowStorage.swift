import CoreData
import Foundation

enum InputFlowStorage {
    static let directoryURL = URL.applicationSupportDirectory.appending(path: "InputFlow", directoryHint: .isDirectory)
    static let storeURL = directoryURL.appending(path: "Main.sqlite", directoryHint: .notDirectory)

    static func loadStore(in container: NSPersistentContainer, at url: URL = storeURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let description = NSPersistentStoreDescription(url: url)
        description.shouldAddStoreAsynchronously = false
        container.persistentStoreDescriptions = [description]

        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
    }
}
