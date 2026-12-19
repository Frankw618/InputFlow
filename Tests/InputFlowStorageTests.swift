import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class InputFlowStorageTests: XCTestCase {
    func testPersonalStoreLocationAndIdentity() {
        XCTAssertEqual(InputFlowStorage.storeURL.lastPathComponent, "Main.sqlite")
        XCTAssertEqual(InputFlowStorage.directoryURL.lastPathComponent, "InputFlow")
        XCTAssertEqual(InputFlowStorage.storeURL.deletingLastPathComponent(), InputFlowStorage.directoryURL)
        XCTAssertEqual(Bundle.main.bundleIdentifier, "com.frank.InputFlow")
    }

    func testPersonalStoreReopenPreservesRulesAndDoesNotRepopulateDeletedRows() throws {
        try withTemporaryStore { url in
            try withContext(at: url) { context in
                XCTAssertEqual(try context.count(for: AppRule.fetchRequest()), 0)
                let rule = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
                rule.bundleId = "com.example.Editor"
                rule.bundleName = "Editor"
                rule.createdAt = Date(timeIntervalSinceReferenceDate: 123.125)
                rule.url = URL(fileURLWithPath: "/Applications/Editor.app")
                rule.doRestoreKeyboard = true
                rule.inputSourceId = "com.apple.inputmethod.SCIM.ITABC"
                let web = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
                web.type = .domain
                web.value = "example.org"
                web.sample = "https://example.org"
                web.inputSourceId = "com.apple.keylayout.US"
                try context.save()
            }
            try withContext(at: url) { context in
                let apps = try context.fetch(AppRule.fetchRequest())
                let websites = try context.fetch(BrowserRule.fetchRequest())
                XCTAssertEqual(apps.count, 1)
                XCTAssertEqual(websites.count, 1)
                XCTAssertEqual(apps.first?.inputSourceId, "com.apple.inputmethod.SCIM.ITABC")
                XCTAssertEqual(apps.first?.doRestoreKeyboard, true)
                XCTAssertEqual(apps.first?.createdAt?.timeIntervalSinceReferenceDate, 123.125)
                XCTAssertEqual(websites.first?.value, "example.org")
                XCTAssertEqual(websites.first?.sample, "https://example.org")
                XCTAssertEqual(websites.first?.inputSourceId, "com.apple.keylayout.US")
                apps.forEach(context.delete)
                websites.forEach(context.delete)
                try context.save()
            }
            try withContext(at: url) { context in
                XCTAssertEqual(try context.count(for: AppRule.fetchRequest()), 0)
                XCTAssertEqual(try context.count(for: BrowserRule.fetchRequest()), 0)
            }
        }
    }

    func testInaccessibleStorageDoesNotFallBackToAnotherDatabase() throws {
        try withTemporaryStore { url in
            let occupied = url.deletingLastPathComponent()
            let bytes = Data("keep".utf8)
            try bytes.write(to: occupied)
            XCTAssertThrowsError(try withContext(at: url) { _ in XCTFail("must stop at the storage failure") })
            XCTAssertEqual(try Data(contentsOf: occupied), bytes)
        }
    }

    private func withTemporaryStore(_ work: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        try work(root.appending(path: "InputFlow", directoryHint: .isDirectory).appending(path: "Main.sqlite", directoryHint: .notDirectory))
    }

    private func withContext(at url: URL, work: (NSManagedObjectContext) throws -> Void) throws {
        let container = NSPersistentContainer(name: "Main")
        try InputFlowStorage.loadStore(in: container, at: url)
        let coordinator = container.persistentStoreCoordinator
        defer {
            container.viewContext.reset()
            for store in coordinator.persistentStores { try? coordinator.remove(store) }
        }
        try work(container.viewContext)
    }
}
