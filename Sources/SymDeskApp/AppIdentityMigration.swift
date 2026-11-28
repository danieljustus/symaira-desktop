import Foundation
import SwiftUI
import SymairaTheme

/// Reads the preferences of another defaults domain without ever writing to
/// it. The production reader uses `CFPreferences`, which on macOS reads the
/// plist of the old bundle identifier even after this app has a new one.
protocol LegacyDefaultsReading {
    /// `nil` means the domain has no readable keys (on macOS this includes a
    /// domain with no plist at all). That is a definitive nothing-to-copy;
    /// the one-time marker is set either way.
    func keys(in domain: String) -> [String]?
    func value(forKey key: String, domain: String) -> Any?
}

struct CFPreferencesReader: LegacyDefaultsReading {
    /// The user's own `~/Library/Preferences/<domain>.plist`. `AnyUser` reads
    /// `/Library/Preferences` and sees none of the user's settings (C1).
    func keys(in domain: String) -> [String]? {
        guard let keys = CFPreferencesCopyKeyList(
            domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost
        ) as? [String] else { return nil }
        return keys
    }

    func value(forKey key: String, domain: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, domain as CFString)
    }
}

/// One-time copy of the old `com.symaira.desktop` defaults domain into the
/// new `com.symaira` domain (product-boundaries revision 11, §18.2 of the
/// umbau plan). It follows `BrainSettingsMigration`: copy only, never remove
/// the old domain, never overwrite a value the new app already has, and run
/// once behind a marker.
///
/// Keys spelled with the old domain as a prefix are re-prefixed
/// (`com.symaira.desktop.updateSkippedTag` becomes
/// `com.symaira.updateSkippedTag`) because `AppUpdateChecker` builds its keys
/// from `DeskUpdatePolicy.preferencePrefix`. Every other key keeps its name
/// (`symdesk.server.url.v1` stays as it is: it is a data key, not a domain).
enum AppIdentityMigration {
    static let legacyDomain = "com.symaira.desktop"
    static let newDomain = "com.symaira"
    /// A `Date`; present once the migration ran. Removing it runs it again.
    static let markerKey = "symaira.defaults.migration.v1"
    /// The lines still to be shown (`[String]`); removed when dismissed.
    static let noticeKey = "symaira.identity.notice"

    /// Keys that belong to a migration itself and must not be copied as data.
    private static let excludedKeys: Set<String> = [
        markerKey, noticeKey,
        BrainSettingsMigration.markerKey, BrainSettingsMigration.noticeKey,
        DictationPreferenceKey.migrationMarker,
    ]

    struct Result: Equatable {
        var alreadyMigrated = false
        var copied: [String] = []
        var keptExisting: [String] = []
        var skipped: [String] = []
        /// No keys were available (including a missing domain). The marker is
        /// written because there is definitively nothing to copy.
        var domainUnavailable = false

        var hasLegacyValues: Bool { !copied.isEmpty || !keptExisting.isEmpty }

        var noticeLines: [String] {
            var lines: [String] = []
            if !copied.isEmpty {
                lines.append("Copied settings from the previous app: \(copied.count) key(s).")
            }
            if !keptExisting.isEmpty {
                lines.append("Kept settings already set in Symaira: \(keptExisting.count) key(s).")
            }
            return lines
        }
    }

    /// Rewrites only the domain prefix; literal data keys are untouched.
    static func newKey(for legacyKey: String) -> String {
        let prefix = legacyDomain + "."
        guard legacyKey.hasPrefix(prefix) else { return legacyKey }
        return newDomain + "." + String(legacyKey.dropFirst(prefix.count))
    }

    @discardableResult
    static func migrateIfNeeded(
        into defaults: UserDefaults = .standard,
        legacyDomain domain: String = AppIdentityMigration.legacyDomain,
        reader: some LegacyDefaultsReading = CFPreferencesReader(),
        now: Date = Date()
    ) -> Result {
        var result = Result()
        guard defaults.object(forKey: markerKey) == nil else {
            result.alreadyMigrated = true
            return result
        }
        // On macOS, CFPreferencesCopyKeyList returns nil for a domain with no
        // plist at all (a fresh install). That is a definitive "nothing to
        // copy", not a transient error: burn the marker so a later write by
        // the old app cannot be copied into the already-running new one.
        guard let availableKeys = reader.keys(in: domain) else {
            result.domainUnavailable = true
            result.skipped.append(domain)
            defaults.set(now, forKey: markerKey)
            return result
        }
        let keys = availableKeys.sorted()
        for key in keys where !excludedKeys.contains(key) {
            guard let value = reader.value(forKey: key, domain: domain) else { continue }
            let target = newKey(for: key)
            if defaults.object(forKey: target) != nil {
                result.keptExisting.append(target)
            } else {
                defaults.set(value, forKey: target)
                result.copied.append(target)
            }
        }
        if keys.isEmpty {
            result.skipped.append(domain)
        }
        let lines = result.noticeLines
        if !lines.isEmpty { defaults.set(lines, forKey: noticeKey) }
        // The marker is only for a verified read; a failed read must retry.
        defaults.set(now, forKey: markerKey)
        return result
    }

    static func pendingNotice(in defaults: UserDefaults = .standard) -> [String]? {
        guard let lines = defaults.stringArray(forKey: noticeKey), !lines.isEmpty else { return nil }
        return lines
    }

    static func dismissNotice(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: noticeKey)
    }
}

/// The notice left by the one-time defaults copy: what moved and what was
/// already set. Non-blocking; a new fact on a later launch (such as a denied
/// keychain prompt) reopens it after an earlier dismissal.
@MainActor
final class AppIdentityNoticeModel: ObservableObject {
    @Published private(set) var lines: [String]?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lines = AppIdentityMigration.pendingNotice(in: defaults)
    }

    func dismiss() {
        AppIdentityMigration.dismissNotice(in: defaults)
        lines = nil
    }
}

struct AppIdentityNoticeBanner: View {
    @StateObject private var model = AppIdentityNoticeModel()

    var body: some View {
        if let lines = model.lines {
            SymairaNotice(
                title: "Settings moved to Symaira",
                message: lines.joined(separator: "\n"),
                tone: .informative,
                onDismiss: { model.dismiss() }
            )
            .padding(.horizontal, SymairaSpacing.xLarge)
            .padding(.top, SymairaSpacing.small)
            .frame(maxWidth: 720)
        }
    }
}

/// Reads the old domain from a supplied map. Used by tests; production uses
/// `CFPreferencesReader` so no test ever touches the real user's plist.
struct InMemoryLegacyDefaultsReader: LegacyDefaultsReading {
    let domains: [String: [String: Any]]
    /// Domains listed here behave like a failed `CFPreferencesCopyKeyList`.
    var unreadable: Set<String> = []

    func keys(in domain: String) -> [String]? {
        guard !unreadable.contains(domain) else { return nil }
        guard let map = domains[domain] else { return [] }
        return Array(map.keys)
    }

    func value(forKey key: String, domain: String) -> Any? {
        domains[domain]?[key]
    }
}
