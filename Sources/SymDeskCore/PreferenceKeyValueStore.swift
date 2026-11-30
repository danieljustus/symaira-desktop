import Foundation

/// The small key/value surface SymDeskCore needs from a preferences store.
///
/// Production passes `UserDefaults.standard`. Tests can inject an in-memory
/// store, so no test has to create a `UserDefaults(suiteName:)` domain in the
/// real user's `~/Library/Preferences` (issue #1422).
public protocol PreferenceKeyValueStoring {
    func object(forKey key: String) -> Any?
    func string(forKey key: String) -> String?
    func bool(forKey key: String) -> Bool
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
    func removeObject(forKey key: String)
}

extension UserDefaults: PreferenceKeyValueStoring {}

/// Process-local key/value store for tests and dry-run checks. A shared `Box`
/// lets a test keep a handle on the stored values, matching the existing
/// `InMemoryServerTokenStore` pattern. No file, plist or user domain is used.
public final class InMemoryPreferenceStore: PreferenceKeyValueStoring, @unchecked Sendable {
    public final class Box: @unchecked Sendable {
        public var values: [String: Any] = [:]
        public init() {}
    }

    private let box: Box

    public init(box: Box = Box()) { self.box = box }

    public var storedValues: [String: Any] { box.values }

    public func object(forKey key: String) -> Any? { box.values[key] }
    public func string(forKey key: String) -> String? { box.values[key] as? String }
    public func bool(forKey key: String) -> Bool { box.values[key] as? Bool ?? false }
    public func data(forKey key: String) -> Data? { box.values[key] as? Data }

    public func set(_ value: Any?, forKey key: String) {
        if let value {
            box.values[key] = value
        } else {
            box.values.removeValue(forKey: key)
        }
    }

    public func removeObject(forKey key: String) {
        box.values.removeValue(forKey: key)
    }
}
