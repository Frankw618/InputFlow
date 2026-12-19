import AppKit
import CoreData
import SwiftUI
import XCTest
@testable import Input_Source_Pro

/// These windows remain hidden. Content, presentation, scheduling and activation
/// are injected, so no production models, system input services or stores start.
@MainActor
final class PreferencesWindowLifecycleTests: XCTestCase {
    func testCloseReleasesContentAndKeepsWindowAndFrame() throws {
        let frame = NSRect(x: 120, y: 180, width: 720, height: 530)
        weak var originalContent: NSViewController?
        weak var originalView: NSView?
        weak var originalWindow: NSWindow?
        // AppKit can autorelease objects during construction, layout and close.
        // Keep the real owner alive while draining those transient references;
        // a retained content tree must still fail the weak assertions below.
        let fixture = try autoreleasepool { () throws -> WindowFixture in
            let fixture = WindowFixture()
            let window = try XCTUnwrap(fixture.controller.window)
            originalWindow = window
            fixture.controller.showPreferences()
            fixture.actions.runAll()
            window.setFrame(frame, display: false)
            originalContent = window.contentViewController
            originalView = window.contentView

            window.close()

            XCTAssertNotNil(originalContent, "Content survives the close callback itself")
            XCTAssertEqual(fixture.events.closed, 1)
            XCTAssertEqual(fixture.events.accessory, 1)
            fixture.actions.runAll()
            XCTAssertNil(window.contentViewController)
            return fixture
        }

        XCTAssertNil(originalContent)
        XCTAssertNil(originalView)
        let window = try XCTUnwrap(fixture.controller.window)
        XCTAssertTrue(window === originalWindow)
        XCTAssertNil(window.contentViewController)
        XCTAssertEqual(window.frame, frame)
        XCTAssertFalse(window.isVisible)

        fixture.controller.showPreferences()
        fixture.actions.runAll()
        XCTAssertEqual(fixture.content.created, 2)
        XCTAssertNotNil(window.contentViewController)
        XCTAssertEqual(window.frame, frame)
        XCTAssertFalse(window.isVisible, "The injected presenter must never order a test window onscreen")
    }

    func testCloseReleasesSwiftUIRootAndItsObservedModel() async throws {
        let lifetime = SwiftUILifetimeReferences()
        let actions = DeferredWindowActions()
        let controller = try autoreleasepool { () throws -> PreferencesWindowController in
            let controller = PreferencesWindowController(
                makeContent: {
                    let model = SwiftUILifetimeModel()
                    let content = NSHostingController(rootView: SwiftUILifetimeView(model: model))
                    lifetime.model = model
                    lifetime.content = content
                    return content
                },
                schedule: { actions.pending.append($0) },
                present: { _ in },
                hasModalInteraction: { false },
                becomeAccessory: {}
            )
            let window = try XCTUnwrap(controller.window)
            controller.showPreferences()
            actions.runAll()
            XCTAssertNotNil(lifetime.model)
            XCTAssertNotNil(lifetime.content)
            XCTAssertFalse(window.isVisible)

            window.close()
            actions.runAll()
            XCTAssertNil(window.contentViewController)
            return controller
        }

        // SwiftUI may defer graph disposal until AppKit finishes its run-loop
        // transaction. Give that transaction a turn while the window owner lives.
        let settled = expectation(description: "SwiftUI disposal transaction completed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 1)

        XCTAssertNil(lifetime.content, "The detached NSHostingController must be released")
        XCTAssertNil(lifetime.model, "The former SwiftUI graph must release its observed model")
        XCTAssertNotNil(controller.window, "The lightweight window owner remains alive during the release checks")
        XCTAssertFalse(try XCTUnwrap(controller.window).isVisible)
    }

    func testCloseInvalidatesPendingPresentation() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.controller.showPreferences()
        window.close()

        fixture.actions.runAll()

        XCTAssertEqual(fixture.events.presented, 0)
        XCTAssertNil(window.contentViewController)
        XCTAssertFalse(window.isVisible)
    }

    func testImmediateReopenKeepsContentAndInvalidatesOldCleanup() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.controller.showPreferences()
        fixture.actions.runAll()
        weak let originalContent = window.contentViewController
        window.close()
        fixture.controller.showPreferences()

        fixture.actions.runAll()

        XCTAssertNotNil(originalContent)
        XCTAssertTrue(window.contentViewController === originalContent)
        XCTAssertEqual(fixture.content.created, 1)
        XCTAssertEqual(fixture.events.presented, 2)
        XCTAssertFalse(window.isVisible)
    }

    func testRepeatedOpenCoalescesPendingPresentationAndReusesContent() {
        let fixture = WindowFixture()
        fixture.controller.showPreferences()
        fixture.controller.showPreferences()
        fixture.controller.showPreferences()

        fixture.actions.runAll()

        XCTAssertEqual(fixture.events.presented, 1)
        XCTAssertEqual(fixture.content.created, 1)
    }

    func testOnlyLatestCloseCanReleaseContentAfterReopenAndClose() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.controller.showPreferences()
        window.close()
        fixture.controller.showPreferences()
        // The test presenter never orders the window back in, so AppKit still
        // considers it closed. Deliver the second close event explicitly.
        fixture.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))

        fixture.actions.runAll()

        XCTAssertEqual(fixture.events.presented, 0)
        XCTAssertEqual(fixture.events.closed, 2)
        XCTAssertNil(window.contentViewController)
    }

    func testModalInteractionBlocksUserCloseAndDeferredUnloading() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.events.modal = true
        XCTAssertFalse(fixture.controller.windowShouldClose(window))

        // Programmatic close bypasses windowShouldClose. Cleanup must still
        // preserve content while another modal interaction owns the session.
        window.close()
        fixture.actions.runAll()
        XCTAssertNotNil(window.contentViewController)

        fixture.events.modal = false
        XCTAssertTrue(fixture.controller.windowShouldClose(window))
        fixture.controller.showPreferences()
        fixture.actions.runAll()
        // As above, presentation is injected and the window stays hidden.
        fixture.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        fixture.actions.runAll()
        XCTAssertNil(window.contentViewController)
    }

    func testModalAppearingBeforeDeferredPresentationKeepsItInControl() {
        let fixture = WindowFixture()
        fixture.controller.showPreferences()
        fixture.events.modal = true

        fixture.actions.runAll()

        XCTAssertEqual(fixture.events.presented, 0, "A queued Settings open must not raise a window over a newer modal interaction")
        fixture.events.modal = false
        fixture.controller.showPreferences()
        fixture.actions.runAll()
        XCTAssertEqual(fixture.events.presented, 1)
    }

    func testAttachedSheetBlocksCloseAndDeferredUnloadingWithoutShowingSheet() throws {
        let fixture = WindowFixture()
        let original = try XCTUnwrap(fixture.controller.window)
        let window = SheetFixtureWindow(contentRect: original.frame, styleMask: [.titled, .closable],
                                        backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentViewController = original.contentViewController
        original.contentViewController = nil
        original.contentView = nil
        fixture.controller.window = window
        window.delegate = fixture.controller
        let sheet = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        window.simulatedSheet = sheet

        XCTAssertFalse(fixture.controller.windowShouldClose(window))
        fixture.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        fixture.actions.runAll()

        XCTAssertNotNil(window.contentViewController)
        XCTAssertFalse(window.isVisible)
        XCTAssertFalse(sheet.isVisible)

        window.simulatedSheet = nil
        XCTAssertTrue(fixture.controller.windowShouldClose(window))
        fixture.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        fixture.actions.runAll()
        XCTAssertNil(window.contentViewController)
    }

    func testUnrelatedCloseNotificationDoesNotDiscardContent() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        let unrelated = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        unrelated.isReleasedWhenClosed = false

        fixture.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: unrelated))
        fixture.actions.runAll()

        XCTAssertEqual(fixture.events.closed, 0)
        XCTAssertEqual(fixture.events.accessory, 0)
        XCTAssertNotNil(window.contentViewController)
    }

    func testRecreatedContentRestoresScrollPosition() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.controller.showPreferences()
        fixture.actions.runAll()
        let firstScroll = try XCTUnwrap(fixture.content.latest?.scroll)
        firstScroll.contentView.scroll(to: NSPoint(x: 90, y: 310))
        firstScroll.reflectScrolledClipView(firstScroll.contentView)
        let expected = firstScroll.contentView.bounds.origin
        XCTAssertGreaterThan(expected.y, 0)
        window.close()
        fixture.actions.runAll()

        fixture.controller.showPreferences()
        fixture.actions.runAll()
        let restored = try XCTUnwrap(fixture.content.latest?.scroll)

        XCTAssertFalse(restored === firstScroll)
        XCTAssertEqual(restored.contentView.bounds.origin.x, expected.x, accuracy: 0.5)
        XCTAssertEqual(restored.contentView.bounds.origin.y, expected.y, accuracy: 0.5)
    }

    func testMissingScrollPathOnRebuildIsIgnored() throws {
        let fixture = WindowFixture()
        let window = try XCTUnwrap(fixture.controller.window)
        fixture.controller.showPreferences()
        fixture.actions.runAll()
        fixture.content.latest?.scroll?.contentView.scroll(to: NSPoint(x: 0, y: 220))
        window.close()
        fixture.actions.runAll()
        fixture.content.includeScroll = false

        fixture.controller.showPreferences()
        fixture.actions.runAll()

        XCTAssertNotNil(window.contentViewController)
        XCTAssertNil(fixture.content.latest?.scroll)
        XCTAssertEqual(fixture.events.presented, 2)
    }
}

@MainActor
final class PreferencesRuleSelectionTests: XCTestCase {
    func testApplicationSelectionIsSeededOnceAndPreservesExplicitEmptySelection() throws {
        let context = try makeContext()
        let first = makeApp("first", in: context)
        let second = makeApp("second", in: context)
        try context.save()
        let selection = PreferencesRuleSelection()
        selection.prepareApplications(first: first, in: context)
        XCTAssertEqual(selection.applications, [first])

        selection.applications = [second]
        selection.prepareApplications(first: first, in: context)
        XCTAssertEqual(selection.applications, [second], "Reopening must not add the first row to an existing selection")
        selection.applications.removeAll()
        selection.prepareApplications(first: first, in: context)
        XCTAssertTrue(selection.applications.isEmpty)
    }

    func testNavigationRetainsSelectionOnSamePageAndResetsWhenPageChanges() throws {
        let context = try makeContext()
        let app = makeApp("app", in: context)
        let browser = makeBrowser(in: context)
        try context.save()
        let navigation = NavigationVM()
        navigation.selection = .appRules
        navigation.ruleSelection.prepareApplications(first: app, in: context)
        navigation.ruleSelection.browsers = [browser]

        navigation.selection = .appRules
        XCTAssertEqual(navigation.ruleSelection.applications, [app])
        XCTAssertEqual(navigation.ruleSelection.browsers, [browser])
        navigation.selection = .browserRules
        XCTAssertTrue(navigation.ruleSelection.applications.isEmpty)
        XCTAssertTrue(navigation.ruleSelection.browsers.isEmpty)
        navigation.selection = .appRules
        navigation.ruleSelection.prepareApplications(first: app, in: context)
        XCTAssertEqual(navigation.ruleSelection.applications, [app])
    }

    func testPendingDeletionSurvivesReconciliationAndRollbackButCommittedDeletionDoesNot() throws {
        let context = try makeContext()
        let app = makeApp("app", in: context)
        let browser = makeBrowser(in: context)
        try context.save()
        let selection = PreferencesRuleSelection()
        selection.applications = [app]
        selection.browsers = [browser]

        context.delete(app)
        context.delete(browser)
        selection.reconcile(in: context)
        XCTAssertEqual(selection.applications, [app])
        XCTAssertEqual(selection.browsers, [browser])
        context.rollback()
        selection.reconcile(in: context)
        XCTAssertEqual(selection.applications, [app])
        XCTAssertEqual(selection.browsers, [browser])

        context.delete(app)
        context.delete(browser)
        try context.save()
        context.processPendingChanges()
        selection.reconcile(in: context)
        XCTAssertTrue(selection.applications.isEmpty)
        XCTAssertTrue(selection.browsers.isEmpty)
    }

    func testContextResetAndForeignContextSelectionsAreRemoved() throws {
        let context = try makeContext()
        let foreignContext = try makeContext()
        let app = makeApp("app", in: context)
        let browser = makeBrowser(in: context)
        let foreignApp = makeApp("foreign", in: foreignContext)
        let foreignBrowser = makeBrowser(in: foreignContext)
        try context.save()
        try foreignContext.save()
        let selection = PreferencesRuleSelection()
        selection.applications = [app, foreignApp]
        selection.browsers = [browser, foreignBrowser]
        selection.reconcile(in: context)
        XCTAssertEqual(selection.applications, [app])
        XCTAssertEqual(selection.browsers, [browser])

        context.reset()
        selection.reconcile(in: context)
        XCTAssertTrue(selection.applications.isEmpty)
        XCTAssertTrue(selection.browsers.isEmpty)
    }

    private func makeApp(_ name: String, in context: NSManagedObjectContext) -> AppRule {
        let rule = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
        rule.bundleId = "test.inputflow.\(name)"
        rule.bundleName = name
        rule.url = URL(fileURLWithPath: "/Applications/Test-\(name).app")
        rule.createdAt = Date()
        return rule
    }

    private func makeBrowser(in context: NSManagedObjectContext) -> BrowserRule {
        let rule = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
        rule.createdAt = Date()
        rule.type = .domain
        rule.value = "example.com"
        return rule
    }

    private func makeContext() throws -> NSManagedObjectContext {
        let modelURL = try XCTUnwrap([Bundle.main, Bundle(for: AppRule.self)].lazy.compactMap {
            $0.url(forResource: "Main", withExtension: "momd")
        }.first)
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelURL))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }
}

@MainActor
private final class WindowFixture {
    let actions = DeferredWindowActions()
    let events = WindowEvents()
    let content = WindowContentFactory()
    let controller: PreferencesWindowController

    init() {
        let actions = actions
        let events = events
        let content = content
        controller = PreferencesWindowController(
            makeContent: { content.make() },
            schedule: { actions.pending.append($0) },
            present: { _ in events.presented += 1 },
            didClose: { events.closed += 1 },
            hasModalInteraction: { events.modal },
            becomeAccessory: { events.accessory += 1 }
        )
    }
}

@MainActor
private final class DeferredWindowActions {
    var pending: [@MainActor () -> Void] = []

    func runAll() {
        while !pending.isEmpty { pending.removeFirst()() }
    }
}

@MainActor
private final class WindowEvents {
    var presented = 0
    var closed = 0
    var accessory = 0
    var modal = false
}

@MainActor
private final class WindowContentFactory {
    var created = 0
    var includeScroll = true
    weak var latest: WindowFixtureContent?

    func make() -> NSViewController {
        created += 1
        let content = WindowFixtureContent(includeScroll: includeScroll)
        latest = content
        return content
    }
}

@MainActor
private final class WindowFixtureContent: NSViewController {
    let scroll: NSScrollView?

    init(includeScroll: Bool) {
        scroll = includeScroll ? NSScrollView(frame: NSRect(x: 10, y: 10, width: 280, height: 180)) : nil
        super.init(nibName: nil, bundle: nil)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        if let scroll {
            scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 1_600))
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            view.addSubview(scroll)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

@MainActor
private final class SheetFixtureWindow: NSWindow {
    var simulatedSheet: NSWindow?
    override var attachedSheet: NSWindow? { simulatedSheet }
}

@MainActor
private final class SwiftUILifetimeReferences {
    weak var model: SwiftUILifetimeModel?
    weak var content: NSViewController?
}

private final class SwiftUILifetimeModel: ObservableObject {
    @Published var title = "Isolated Settings content"
}

private struct SwiftUILifetimeView: View {
    @ObservedObject var model: SwiftUILifetimeModel

    var body: some View {
        Text(model.title).frame(width: 400, height: 300)
    }
}
