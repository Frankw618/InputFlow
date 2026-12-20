import AppKit
import Combine
import CoreData
import XCTest
@testable import Input_Source_Pro

@MainActor
final class KeyboardDecisionTests: XCTestCase {
    func testLegacyRestorePreferenceCannotChangeRulesOrReenableHistoryOnImport() throws {
        let name = "InputFlow.RetiredPreference." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = "isRestorePreviouslyUsedInputSource"
        var preferences = Preferences(defaults: defaults)
        preferences.systemWideDefaultKeyboardId = "US"
        let before = ApplicationVM.SwitchingPreferences(preferences)
        defaults.set(true, forKey: key)
        XCTAssertEqual(ApplicationVM.SwitchingPreferences(preferences), before)
        defaults.removeObject(forKey: key)
        let legacy = try JSONDecoder().decode(SettingsBackupPreferences.self, from:
            JSONSerialization.data(withJSONObject: [key: true, "browserAddressDefaultKeyboardId": "DE"]))
        XCTAssertEqual(legacy.isRestorePreviouslyUsedInputSource, true)
        legacy.apply(to: &preferences)
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertEqual(preferences.systemWideDefaultKeyboardId, "US")
        XCTAssertEqual(preferences.browserAddressDefaultKeyboardId, "DE")
        let fresh = SettingsBackupPreferences(preferences, launchAtLogin: false)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(fresh)) as? [String: Any])
        XCTAssertNil(object[key])
    }

    func testDefaultPrecedenceWithOldAppAndWebsiteFlagsAndNoHistory() throws {
        let name = "InputFlow.FixedDefaults." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "isRestorePreviouslyUsedInputSource")
        let access = PermissionsVM(check: { true }, refreshEvents: Empty().eraseToAnyPublisher())
        let vm = PreferencesVM(permissionsVM: access, preferences: Preferences(defaults: defaults)) { container in
            try container.persistentStoreCoordinator.addPersistentStore(ofType: NSInMemoryStoreType,
                configurationName: nil, at: nil)
        }
        XCTAssertNil(vm.startupError)
        let sources = try XCTUnwrap(InputSource.selectableSources())
        let first = try XCTUnwrap(sources.first)
        let second = try XCTUnwrap(sources.last)
        XCTAssertNotEqual(first, second)
        let host = NSRunningApplication.current
        let ordinary = AppKind.normal(app: host)
        func selection(_ app: AppKind) -> InputSource? {
            PreferencesVM.KeyboardDecision(vm) { sources }.selection(for: app)
        }
        XCTAssertNil(selection(ordinary))
        vm.update { $0.systemWideDefaultKeyboardId = first.persistentIdentifier }
        XCTAssertEqual(selection(ordinary), first)
        let context = vm.container.viewContext
        let rule = NSEntityDescription.insertNewObject(forEntityName: "AppRule", into: context) as! AppRule
        rule.bundleId = try XCTUnwrap(host.bundleIdentifier)
        rule.bundleName = "Test Host"
        rule.url = try XCTUnwrap(host.bundleURL)
        rule.createdAt = Date()
        rule.inputSourceId = second.persistentIdentifier
        rule.doRestoreKeyboard = true
        let web = NSEntityDescription.insertNewObject(forEntityName: "BrowserRule", into: context) as! BrowserRule
        web.inputSourceId = first.persistentIdentifier
        web.keyboardRestoreStrategyRaw = "RestorePreviouslyUsedOne"
        web.value = "example.com"
        web.type = .domain
        try context.save()
        func page(_ address: Bool = false, complete: Bool = true) -> AppKind {
            .browser(app: host, info: AppKind.makeBrowserInfo(url: URL(string: "https://example.com/"), rule: web,
                isFocusedOnAddressBar: address, isRuleLookupComplete: complete))
        }
        XCTAssertEqual(selection(ordinary), second)
        XCTAssertEqual(selection(page()), first)
        XCTAssertNil(selection(page(complete: false)))
        vm.update { $0.browserAddressDefaultKeyboardId = second.persistentIdentifier }
        XCTAssertEqual(selection(page(true)), second)
        web.inputSourceId = ""
        rule.doRestoreKeyboard = false
        rule.doNotRestoreKeyboard = true
        try context.save()
        XCTAssertEqual(selection(page()), second)
        rule.inputSourceId = ""
        try context.save()
        XCTAssertEqual(selection(ordinary), first)
        XCTAssertEqual(selection(page()), first)
        vm.update { $0.systemWideDefaultKeyboardId = "" }
        XCTAssertNil(selection(ordinary))
        XCTAssertNil(selection(page()))
        XCTAssertEqual(selection(page(true)), second)
    }

    func testOnlyStableSafariAndChromeHaveIndependentWebsitePreferences() throws {
        XCTAssertEqual(Browser.allCases.map(\.rawValue), ["com.apple.Safari", "com.google.Chrome"])
        let name = "InputFlow.BrowserTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "isEnableURLSwitchForSafari")
        var preferences = Preferences(defaults: defaults)
        XCTAssertTrue(preferences[.safari])
        XCTAssertFalse(preferences[.chrome])
        preferences[.chrome] = true
        XCTAssertTrue(defaults.bool(forKey: "isEnableURLSwitchForChrome"))
        XCTAssertTrue(preferences[.safari])
        preferences[.safari] = false
        XCTAssertTrue(preferences[.chrome])
        XCTAssertNil(Browser(rawValue: "com.example.browser"))
        for browser in Browser.allCases {
            XCTAssertFalse(browser.displayName.isEmpty)
            var backup = SettingsBackupPreferences()
            backup.enabledBrowsers = [browser]
            let record = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: [String]]
            XCTAssertEqual(record, ["enabledBrowsers": [browser.rawValue]])
        }
    }
}
