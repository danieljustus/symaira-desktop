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
/// - `dictation.enabled` is never copied. Dictation listens to the keyboard and writes text
///   into other apps, so it starts in this app only after a deliberate act here. When the
///   agent had it on, `dictation.migration.wasEnabled` is set, which makes Settings show a
///   one-time hint with a button that opens the normal enable confirmation. Nothing arms the
///   key tap, shows the menu bar item or downloads a model before that.
enum DictationMigration {
    /// Defaults domain of the Meet agent.
    static var legacyDomain: String { LegacyAgent.bundleID }

    /// The preferences that are copied. The on/off switch is deliberately not one of them.
    static let keys = [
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
        /// The agent had dictation on, so Settings shows a one-time hint.
        var legacyWasEnabled = false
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
        if legacyWasEnabled(reader: reader), !defaults.bool(forKey: DictationPreferenceKey.enabled) {
            defaults.set(true, forKey: DictationPreferenceKey.migrationWasEnabled)
            result.legacyWasEnabled = true
        }
        defaults.set(now, forKey: DictationPreferenceKey.migrationMarker)
        return result
    }

    /// The agent had dictation on (a real boolean `true`; anything else counts as off).
    private static func legacyWasEnabled(reader: some LegacyPreferencesReading) -> Bool {
        let value = reader.value(forKey: DictationPreferenceKey.enabled, domain: legacyDomain)
        return (value as? NSNumber)?.boolValue ?? false
    }

    /// The value in the type the key is read with, or `nil` when it does not fit.
    private static func validated(_ value: Any, for key: String) -> Any? {
        switch key {
        case DictationPreferenceKey.alwaysType:
            return (value as? NSNumber).map { $0.boolValue }
        case DictationPreferenceKey.hotkey:
            return (value as? String).flatMap(DictationHotkey.init(rawValue:))?.rawValue
        case DictationPreferenceKey.engine:
            return (value as? String).flatMap(DictationEngineChoice.init(rawValue:))?.rawValue
        case DictationPreferenceKey.vaultPath:
            // Empty meant "SYMAIRA_VAULT" in the agent; here empty means "the active vault",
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
