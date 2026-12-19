import Combine
import XCTest
@testable import Input_Source_Pro

@MainActor
final class PermissionsVMTests: XCTestCase {
    @MainActor
    func testFloatingRulePromptRequiresBothModeAndLivePermission() {
        for enabled in [true, false] {
            for trusted in [true, false] {
                XCTAssertEqual(PreferencesVM.needsEnhancedModePrompt(bundleIdentifier: "com.apple.campo",
                                                                      enabled: enabled, trusted: trusted),
                               !(enabled && trusted))
                XCTAssertFalse(PreferencesVM.needsEnhancedModePrompt(bundleIdentifier: "com.example.app",
                                                                      enabled: enabled, trusted: trusted))
            }
        }
    }

    func testGrantRevokeAndRegrantAreAllPublishedWithoutRepeatedValues() {
        let events = PassthroughSubject<Void, Never>()
        var permitted = false
        var checks = 0
        let model = PermissionsVM(check: { checks += 1; return permitted }, refreshEvents: events.eraseToAnyPublisher())
        var values: [Bool] = []
        let token = model.$isAccessibilityEnabled.sink { values.append($0) }
        defer { token.cancel() }

        events.send(())
        permitted = true
        events.send(())
        events.send(())
        permitted = false
        events.send(())
        permitted = true
        events.send(())

        XCTAssertEqual(values, [false, true, false, true])
        XCTAssertEqual(checks, 6)
    }

    func testInitiallyGrantedPermissionStillDetectsRevocation() {
        let events = PassthroughSubject<Void, Never>()
        var permitted = true
        let model = PermissionsVM(check: { permitted }, refreshEvents: events.eraseToAnyPublisher())
        XCTAssertTrue(model.isAccessibilityEnabled)
        permitted = false
        events.send(())
        XCTAssertFalse(model.isAccessibilityEnabled)
    }

    func testDeinitializationCancelsInjectedRefreshStream() {
        let events = PassthroughSubject<Void, Never>()
        var checks = 0
        var subscriptions = 0
        var cancellations = 0
        let refreshEvents = events.handleEvents(
            receiveSubscription: { _ in subscriptions += 1 },
            receiveCancel: { cancellations += 1 }
        ).eraseToAnyPublisher()
        var model: PermissionsVM? = PermissionsVM(check: { checks += 1; return false }, refreshEvents: refreshEvents)
        weak let weakModel = model
        XCTAssertEqual(subscriptions, 1)
        events.send(())
        XCTAssertEqual(checks, 2)
        model = nil
        events.send(())
        XCTAssertNil(weakModel)
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(checks, 2)
    }
}
