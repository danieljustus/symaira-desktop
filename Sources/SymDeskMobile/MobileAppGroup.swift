import Foundation

/// Daniel's 2026-11-27 decision: the renamed iOS app, share extension and
/// widget keep using the single existing App Group. There is no new group,
/// no container copy and no second suite to fall back to, so an old share
/// item cannot be ingested twice and an old inbox write is never orphaned.
enum MobileAppGroup {
    static let groupID = "group.com.symaira.desktop.ios"

    static func defaults() -> UserDefaults? {
        UserDefaults(suiteName: groupID)
    }
}

/// Direct read of the one shared suite. Kept as a seam so tests can inject
/// an isolated `UserDefaults` suite without touching a real group container.
enum MobileAppGroupStore {
    static func object(forKey key: String, in defaults: UserDefaults) -> Any? {
        defaults.object(forKey: key)
    }
}
