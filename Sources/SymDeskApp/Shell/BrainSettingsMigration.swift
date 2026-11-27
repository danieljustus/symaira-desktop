import Foundation
import SymairaTheme

/// Reads one preference of the Brain app's defaults domain. Only reads: there is
/// no write method, so the migration cannot change the old app's settings. (A
/// separate type from the dictation migration's reader: the Agents side does not
/// share code with the human-only side, `AgentBoundaryTests`.)
protocol BrainPreferencesReading {
    func value(forKey key: String, domain: String) -> Any?
}

/// The real reader. The app is not sandboxed, so `CFPreferences` reads the plist of
/// `com.symaira.brain` (`~/Library/Preferences/com.symaira.brain.plist`).
struct CFBrainPreferencesReader: BrainPreferencesReading {
    func value(forKey key: String, domain: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }
}

/// One-time copy of the old Symaira Brain app's settings into Desktop's standard
/// defaults domain (module plan section 4, package A5a-1).
///
/// - It copies, never moves: the Brain domain is only read (`CFPreferences`; the
///   app is not sandboxed), so the old app keeps working and the way back is
///   deleting `brain.migration.v1`.
/// - A key already set in Desktop is never overwritten, also not after the
///   marker was removed and the migration runs again.
/// - It runs once, guarded by `brain.migration.v1` (a `Date`). When the Brain
///   domain holds none of the keys the marker is set silently: no notice.
/// - Least privilege: a stored `false` for Dry Run (live sync) is not carried
///   over; Desktop starts in Dry Run and the notice says so.
/// - It never touches `symbrain` config, data or audit directories.
///
/// | Brain key (`com.symaira.brain`) | Desktop key | Rule |
/// | --- | --- | --- |
/// | `binaryPathOverride` | `brain.binaryPathOverride` | only if it still names an executable file |
/// | `syncDryRun` | `brain.syncDryRun` | only `true` |
/// | `symbrain_appearance` | `symdesk.appearance` | only if Desktop's is unset |
/// | `com.symaira.brain.autoCheckEnabled` | `com.symaira.autoCheckEnabled` | copy |
/// | `com.symaira.brain.updateSkippedTag` | none | dropped |
/// | SceneStorage `brain.destination` | none | window state, not migrated |
///
/// The old app built from this repository since A2.4 stores Dry Run as
/// `brain.syncDryRun` (the released app used `syncDryRun`); both follow the
/// same rule and any stored `false` wins. It also stores `brain.syncProjectDirectory`
/// there; the released app had no such setting and a folder is never carried
/// over, so no sync runs until the user chooses one in Desktop.
enum BrainSettingsMigration {
    /// Defaults domain of the old Brain app.
    static let legacyDomain = "com.symaira.brain"
    /// A `Date`; present once the migration ran. Removing it runs it again.
    static let markerKey = "brain.migration.v1"
    /// The notice lines still to be shown (`[String]`); removed when dismissed.
    static let noticeKey = "brain.migration.notice"

    /// Keys of the Brain domain.
    enum LegacyKey {
        static let binaryPathOverride = "binaryPathOverride"
        static let syncDryRun = "syncDryRun"
        /// Written by the old app built from this repository since A2.4.
        static let syncDryRunRepoBuild = AgentsPreferenceKey.syncDryRun
        static let appearance = "symbrain_appearance"
        static let autoCheckEnabled = "com.symaira.brain.autoCheckEnabled"
        static let updateSkippedTag = "com.symaira.brain.updateSkippedTag"

        /// Every key whose presence means the Brain domain has settings to migrate.
        static let all = [
            binaryPathOverride, syncDryRun, syncDryRunRepoBuild, appearance, autoCheckEnabled, updateSkippedTag,
        ]
    }

    /// Where `AppUpdateChecker` keeps Check on Launch for Desktop's prefix.
    static let autoCheckEnabledKey = DeskUpdatePolicy.preferencePrefix + ".autoCheckEnabled"

    struct Dropped: Equatable {
        /// The key in the Brain domain.
        var legacyKey: String
        /// Why it was not carried over, in the words of the notice.
        var reason: String
    }

    struct Result: Equatable {
        /// The marker was already set: nothing was read.
        var alreadyMigrated = false
        /// The Brain domain held at least one of the keys.
        var foundSettings = false
        /// Desktop keys written.
        var copied: [String] = []
        /// Desktop keys that were already set, so the Brain value was not used.
        var keptExisting: [String] = []
        var dropped: [Dropped] = []
        /// The text of the one-time notice; empty when there is nothing to say.
        var noticeLines: [String] = []
    }

    @discardableResult
    static func migrateIfNeeded(
        into defaults: UserDefaults = .standard,
        reader: some BrainPreferencesReading = CFBrainPreferencesReader(),
        home: String = NSHomeDirectory(),
        now: Date = Date()
    ) -> Result {
        var result = Result()
        if defaults.object(forKey: markerKey) != nil {
            result.alreadyMigrated = true
            return result
        }
        func read(_ key: String) -> Any? { reader.value(forKey: key, domain: legacyDomain) }
        result.foundSettings = LegacyKey.all.contains { read($0) != nil }
        guard result.foundSettings else {
            defaults.set(now, forKey: markerKey)
            return result
        }

        migrateBinaryPath(read(LegacyKey.binaryPathOverride), into: defaults, home: home, result: &result)
        migrateDryRun(
            [read(LegacyKey.syncDryRun), read(LegacyKey.syncDryRunRepoBuild)].compactMap { $0 },
            into: defaults, result: &result)
        if let value = read(LegacyKey.appearance) {
            migrateAppearance(value, into: defaults, result: &result)
        }
        if let value = read(LegacyKey.autoCheckEnabled).flatMap(boolean) {
            copy(value, to: autoCheckEnabledKey, into: defaults, result: &result)
        }
        if read(LegacyKey.updateSkippedTag) != nil {
            result.dropped.append(
                Dropped(
                    legacyKey: LegacyKey.updateSkippedTag,
                    reason: "The Brain version you skipped means nothing for Desktop releases."))
        }

        result.noticeLines = noticeLines(for: result, defaults: defaults)
        if !result.noticeLines.isEmpty { defaults.set(result.noticeLines, forKey: noticeKey) }
        defaults.set(now, forKey: markerKey)
        return result
    }

    // MARK: - Rules

    private static func migrateBinaryPath(
        _ value: Any?, into defaults: UserDefaults, home: String, result: inout Result
    ) {
        guard let raw = value as? String else { return }
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let key = AgentsPreferenceKey.binaryPathOverride
        guard defaults.object(forKey: key) == nil else {
            result.keptExisting.append(key)
            return
        }
        switch BrainBinaryOverride.validate(path, home: home) {
        case .valid:
            copy(path, to: key, into: defaults, result: &result)
        case .automatic:
            return
        case .invalid:
            result.dropped.append(
                Dropped(
                    legacyKey: LegacyKey.binaryPathOverride,
                    reason: "The path \(path) is not an absolute path to an executable file. "
                        + "Symaira looks for its CLI by itself; set a path in Settings ▸ Agents if you need one."))
        }
    }

    /// Only a stored `true` is carried over, and only when no stored value says `false`.
    private static func migrateDryRun(_ values: [Any], into defaults: UserDefaults, result: inout Result) {
        let stored = values.compactMap(boolean)
        guard !stored.isEmpty else { return }
        let key = AgentsPreferenceKey.syncDryRun
        guard defaults.object(forKey: key) == nil else {
            result.keptExisting.append(key)
            return
        }
        if stored.contains(false) {
            result.dropped.append(
                Dropped(
                    legacyKey: LegacyKey.syncDryRun,
                    reason: "Brain had Dry Run off, so syncs wrote to your harness files. "
                        + "A live setting is not carried over; Desktop starts in Dry Run."))
            return
        }
        copy(true, to: key, into: defaults, result: &result)
    }

    private static func migrateAppearance(_ value: Any, into defaults: UserDefaults, result: inout Result) {
        guard let raw = value as? String, SymairaAppearance(rawValue: raw) != nil else { return }
        copy(raw, to: DeskPreferenceKey.appearance, into: defaults, result: &result)
    }

    /// Writes `value` unless Desktop already has something under `key`.
    private static func copy(_ value: Any, to key: String, into defaults: UserDefaults, result: inout Result) {
        if defaults.object(forKey: key) != nil {
            result.keptExisting.append(key)
        } else {
            defaults.set(value, forKey: key)
            result.copied.append(key)
        }
    }

    /// A real boolean (what `CFPreferences` returns for `<true/>`/`<false/>`); strings and
    /// numbers are not guessed at.
    private static func boolean(_ value: Any) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    // MARK: - Notice

    private static let labels: [(key: String, label: String)] = [
        (AgentsPreferenceKey.binaryPathOverride, "the Symaira CLI path"),
        (AgentsPreferenceKey.syncDryRun, "Dry Run"),
        (DeskPreferenceKey.appearance, "Appearance"),
        (autoCheckEnabledKey, "Check on Launch"),
    ]

    private static func noticeLines(for result: Result, defaults: UserDefaults) -> [String] {
        // Settings were found but none of them changed anything: nothing to tell.
        guard !(result.copied.isEmpty && result.keptExisting.isEmpty && result.dropped.isEmpty) else { return [] }
        var lines: [String] = []
        let copied = labels.filter { result.copied.contains($0.key) }.map(\.label)
        if !copied.isEmpty {
            lines.append("Copied from the former Brain app: " + copied.joined(separator: ", ") + ".")
        }
        let kept = labels.filter { result.keptExisting.contains($0.key) }.map(\.label)
        if !kept.isEmpty {
            lines.append("Already set in Desktop, so not changed: " + kept.joined(separator: ", ") + ".")
        }
        for item in result.dropped { lines.append(item.reason) }
        if AgentsPreferenceKey.isSyncDryRun(in: defaults) {
            lines.append("Sync runs as a Dry Run until you switch it off in Agents ▸ Harnesses.")
        }
        lines.append("The former Brain app keeps its own settings; nothing was removed there.")
        return lines
    }

    /// The notice that is still to be shown, or `nil`.
    static func pendingNotice(in defaults: UserDefaults = .standard) -> [String]? {
        guard let lines = defaults.stringArray(forKey: noticeKey), !lines.isEmpty else { return nil }
        return lines
    }

    /// Ends the notice for good. The marker stays: the migration does not run again.
    static func dismissNotice(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: noticeKey)
    }
}
