import Foundation

@propertyWrapper
struct UserDefault<Value> {
    private let key: String
    private let defaults: UserDefaults
    private let fallback: Value

    var wrappedValue: Value {
        get { defaults.object(forKey: key) as? Value ?? fallback }
        set { defaults.set(newValue, forKey: key) }
    }

    init(wrappedValue: Value, _ key: String, userDefaults: UserDefaults = .standard) {
        self.key = key
        defaults = userDefaults
        fallback = wrappedValue
        defaults.register(defaults: [key: wrappedValue])
    }
}
