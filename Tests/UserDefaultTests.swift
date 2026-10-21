import Combine
import XCTest
@testable import Input_Source_Pro

final class UserDefaultTests: XCTestCase {
    func testMalformedStoredValueFallsBackWithoutOverwritingIt() {
        let defaults = TestDefaults()
        defaults.set("unexpected", forKey: "enabled")
        var preference = UserDefault(wrappedValue: false, "enabled", userDefaults: defaults)
        XCTAssertFalse(preference.wrappedValue)
        XCTAssertEqual(defaults.object(forKey: "enabled") as? String, "unexpected")
        preference.wrappedValue = true
        XCTAssertTrue(preference.wrappedValue)
    }

    func testNestedPreferenceMutationPublishesTheUpdatedValue() {
        let model = TestModel(defaults: TestDefaults())
        var values: [Bool] = []
        let subscription = model.$preferences.map(\.enabled).sink { values.append($0) }
        model.preferences.enabled = true
        model.preferences.enabled = false
        XCTAssertEqual(values, [false, true, false])
        subscription.cancel()
    }
}

private struct TestPreferences {
    @UserDefault var enabled: Bool
    init(defaults: UserDefaults) {
        _enabled = UserDefault(wrappedValue: false, "enabled", userDefaults: defaults)
    }
}

private final class TestModel {
    @Published var preferences: TestPreferences
    init(defaults: UserDefaults) { preferences = TestPreferences(defaults: defaults) }
}

private final class TestDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    private var fallbacks: [String: Any] = [:]
    init() { super.init(suiteName: "InputFlow.UserDefaultTests")! }
    override func register(defaults registrationDictionary: [String: Any]) { fallbacks.merge(registrationDictionary) { _, new in new } }
    override func object(forKey key: String) -> Any? { values[key] ?? fallbacks[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
}
