import AppKit
import XCTest
@testable import Input_Source_Pro

/// Verifies the pure window logic behind `AppDelegate`'s decision to suppress the
/// Preferences window when an activation is the side effect of an `open` URL
/// action (rather than a genuine user activation).
final class URLActivationSuppressionTests: XCTestCase {
    private let base = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private let window: TimeInterval = 2

    func testHostedTestDetectionCoversEnvironmentAndLoadedRuntime() {
        for key in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"] {
            XCTAssertTrue(AppDelegate.isTestEnvironment(environment: [key: "test"], hasXCTestRuntime: false))
        }
        XCTAssertTrue(AppDelegate.isTestEnvironment(environment: [:], hasXCTestRuntime: true))
        XCTAssertFalse(AppDelegate.isTestEnvironment(environment: [:], hasXCTestRuntime: false))
    }

    @MainActor
    func testHostedCallbacksLeaveProductionRuntimeUninitialized() {
        let delegate = AppDelegate(isTestHost: true)

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        delegate.application(NSApplication.shared, open: [URL(string: "inputflow://import?path=/tmp/test.json")!])
        delegate.openPreferencesAtFirstLaunch()
        delegate.openPreferences()
        delegate.updateInstallVersionInfo()

        XCTAssertNil(delegate.preferencesVM)
        XCTAssertNil(delegate.permissionsVM)
        XCTAssertNil(delegate.applicationVM)
        XCTAssertNil(delegate.inputSourceVM)
        XCTAssertNil(delegate.inputSourceCoordinator)
        XCTAssertNil(delegate.statusItemController)
        XCTAssertNil(delegate.cursorLagFixModel)
        XCTAssertNil(delegate.cursorServiceRecoveryModel)
        XCTAssertNil(delegate.loginItemModel)
        XCTAssertNil(delegate.settingsImportCoordinator)
    }

    @MainActor
    func testHostedReopenLeavesProductionRuntimeUninitialized() {
        let delegate = AppDelegate(isTestHost: true)

        for hasVisibleWindows in [false, true] {
            XCTAssertFalse(delegate.applicationShouldHandleReopen(
                NSApplication.shared,
                hasVisibleWindows: hasVisibleWindows
            ))
        }

        XCTAssertNil(delegate.preferencesVM)
        XCTAssertNil(delegate.applicationVM)
        XCTAssertNil(delegate.inputSourceCoordinator)
        XCTAssertNil(delegate.statusItemController)
    }

    @MainActor
    func testNativeMenuUsesSettingsActionAndStandardEditingCommands() throws {
        let menu = AppMenu(title: "")
        let items = menu.items.flatMap { $0.submenu?.items ?? [] }
        let settings = try XCTUnwrap(items.first { $0.keyEquivalent == "," })
        XCTAssertEqual(settings.action, #selector(AppDelegate.openPreferences))
        XCTAssertTrue(items.contains { $0.action == #selector(NSWindow.performClose(_:)) })
        XCTAssertFalse(items.contains { ["New", "Open", "Save", "Save As...", "Export"].contains($0.title) })
        for action in ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"] {
            let item = try XCTUnwrap(items.first { $0.action == Selector(action) })
            XCTAssertNil(item.target)
        }
    }

    func testNoRecentURLActionDoesNotSuppress() {
        XCTAssertFalse(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: nil, now: base, window: window
        ))
    }

    func testActivationWithinWindowSuppresses() {
        XCTAssertTrue(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base.addingTimeInterval(0.1), window: window
        ))
    }

    func testActivationAtSameInstantSuppresses() {
        XCTAssertTrue(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base, window: window
        ))
    }

    func testActivationJustInsideWindowSuppresses() {
        XCTAssertTrue(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base.addingTimeInterval(window - 0.001), window: window
        ))
    }

    func testActivationAtWindowBoundaryDoesNotSuppress() {
        // The boundary is exclusive: exactly `window` later counts as a fresh
        // activation, not part of the `open` burst.
        XCTAssertFalse(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base.addingTimeInterval(window), window: window
        ))
    }

    func testActivationAfterWindowDoesNotSuppress() {
        // The original one-shot flag could linger and swallow this; the timestamp
        // window auto-expires, so a later genuine activation still opens Preferences.
        XCTAssertFalse(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base.addingTimeInterval(60), window: window
        ))
    }

    func testActivationBeforeURLActionDoesNotSuppress() {
        // A timestamp in the future (out-of-order delivery / clock skew) must not
        // suppress a real activation.
        XCTAssertFalse(AppDelegate.shouldSuppressPreferences(
            lastURLActionAt: base, now: base.addingTimeInterval(-1), window: window
        ))
    }
}
