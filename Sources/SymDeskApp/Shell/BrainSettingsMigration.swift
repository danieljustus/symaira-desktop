import Foundation

/// STUB for the red run of the tests; replaced by the real implementation.
enum BrainSettingsMigration {
    static let legacyDomain = "com.symaira.brain"
    static let markerKey = "brain.migration.v1"
    static let noticeKey = "brain.migration.notice"

    struct Dropped: Equatable {
        var legacyKey: String
        var reason: String
    }

    struct Result: Equatable {
        var alreadyMigrated = false
        var foundSettings = false
        var copied: [String] = []
        var keptExisting: [String] = []
        var dropped: [Dropped] = []
        var noticeLines: [String] = []
    }

    @discardableResult
    static func migrateIfNeeded(
        into defaults: UserDefaults = .standard,
        reader: some LegacyPreferencesReading = CFLegacyPreferencesReader(),
        home: String = NSHomeDirectory(),
        now: Date = Date()
    ) -> Result {
        Result()
    }

    static func pendingNotice(in defaults: UserDefaults = .standard) -> [String]? { nil }
    static func dismissNotice(in defaults: UserDefaults = .standard) {}
}
