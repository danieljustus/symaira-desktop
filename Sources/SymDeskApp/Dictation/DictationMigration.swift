import Foundation
import SymDictationCore

/// Reads one preference of another app's defaults domain.
protocol LegacyPreferencesReading {
    func value(forKey key: String, domain: String) -> Any?
}

/// The real reader. The app is not sandboxed, so `CFPreferences` can read the plist of the
/// Meet agent (`~/Library/Preferences/dev.symaira.symmeet.agent.plist`). It only reads.
struct CFLegacyPreferencesReader: LegacyPreferencesReading {
    func value(forKey key: String, domain: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }
}

/// One-time copy of the dictation settings from the Meet agent's defaults domain into the
/// Desktop domain.
///
/// - It copies, never moves: the agent's plist is not touched.
/// - A key already set in the Desktop domain is never overwritten.
/// - It runs once, guarded by `dictation.migration.v1` (a `Date`), also when the agent's
///   domain does not exist.
/// - A value of the wrong type or an unknown enum value is skipped, not repaired.
/// - `dictation.enabled` is copied as stored. That does not start dictation: the permissions
///   belong to another app identity now, so `DictationService.resumeIfEnabled()` finds them
///   missing and stays off until the user grants them (and the legacy agent notice says so).
enum DictationMigration {
    /// Defaults domain of the Meet agent.
    static var legacyDomain: String { LegacyAgent.bundleID }

    static let keys = [
        DictationPreferenceKey.enabled,
        DictationPreferenceKey.hotkey,
        DictationPreferenceKey.alwaysType,
        DictationPreferenceKey.vaultPath,
        DictationPreferenceKey.engine,
    ]

    struct Result: Equatable {
        /// The marker was already set: nothing was read.
        var alreadyMigrated = false
        var copied: [String] = []
        /// Present in the agent's domain but already set in Desktop's.
        var keptExisting: [String] = []
    }

    @discardableResult
    static func migrateIfNeeded(
        into defaults: UserDefaults = .standard,
        reader: some LegacyPreferencesReading = CFLegacyPreferencesReader(),
        now: Date = Date()
    ) -> Result {
        var result = Result()
        if defaults.object(forKey: DictationPreferenceKey.migrationMarker) != nil {
            result.alreadyMigrated = true
            return result
        }
        for key in keys {
            guard let legacy = reader.value(forKey: key, domain: legacyDomain),
                let value = validated(legacy, for: key)
            else { continue }
            if defaults.object(forKey: key) != nil {
                result.keptExisting.append(key)
                continue
            }
            defaults.set(value, forKey: key)
            result.copied.append(key)
        }
        defaults.set(now, forKey: DictationPreferenceKey.migrationMarker)
        return result
    }

    /// The value in the type the key is read with, or `nil` when it does not fit.
    private static func validated(_ value: Any, for key: String) -> Any? {
        switch key {
        case DictationPreferenceKey.enabled, DictationPreferenceKey.alwaysType:
            return (value as? NSNumber).map { $0.boolValue }
        case DictationPreferenceKey.hotkey:
            return (value as? String).flatMap(DictationHotkey.init(rawValue:))?.rawValue
        case DictationPreferenceKey.engine:
            return (value as? String).flatMap(DictationEngineChoice.init(rawValue:))?.rawValue
        case DictationPreferenceKey.vaultPath:
            // Empty meant "SYMDESK_VAULT" in the agent; here empty means "the active vault",
            // so an empty value is not carried over.
            guard let path = value as? String,
                !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return path
        default:
            return nil
        }
    }
}
