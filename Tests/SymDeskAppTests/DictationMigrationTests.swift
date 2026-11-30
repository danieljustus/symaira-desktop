import SymDictationCore
import XCTest

@testable import SymDesk

/// One-time copy of the dictation settings from the Meet agent's defaults domain.
///
/// The four preferences are copied; the on/off switch is not. Dictation listens to the
/// keyboard, so only a deliberate act in this app turns it on. When the agent had it on, the
/// migration leaves a marker that makes Settings show a one-time hint.
final class DictationMigrationTests: XCTestCase {
    private struct FakeReader: LegacyPreferencesReading {
        var values: [String: [String: Any]] = [:]
        func value(forKey key: String, domain: String) -> Any? { values[domain]?[key] }
    }

    private func makeDefaults() -> UserDefaults {
        let name = IsolatedDefaults.domain("dictation-migration")
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return defaults
    }

    private let agent = "dev.symaira.symmeet.agent"

    private func legacy(_ values: [String: Any]) -> FakeReader {
        FakeReader(values: [agent: values])
    }

    func testTheLegacyDomainIsTheAgentsBundleIdentifier() {
        XCTAssertEqual(DictationMigration.legacyDomain, agent)
        XCTAssertEqual(
            DictationMigration.keys,
            ["dictation.hotkey", "dictation.alwaysType", "dictation.vaultPath", "dictation.engine"],
            "the on/off switch is not among the copied keys")
        XCTAssertFalse(DictationMigration.keys.contains(DictationPreferenceKey.enabled))
        XCTAssertEqual(DictationPreferenceKey.migrationWasEnabled, "dictation.migration.wasEnabled")
    }

    func testCopiesTheFourPreferencesNotTheSwitchAndSetsTheMarkers() {
        let defaults = makeDefaults()
        let now = Date(timeIntervalSince1970: 1_000)
        let result = DictationMigration.migrateIfNeeded(
            into: defaults,
            reader: legacy([
                "dictation.enabled": true, "dictation.hotkey": "rightOption",
                "dictation.alwaysType": true, "dictation.vaultPath": "/old/vault",
                "dictation.engine": "whisperKit",
            ]),
            now: now)
        XCTAssertEqual(result.copied.sorted(), DictationMigration.keys.sorted())
        XCTAssertEqual(result.copied.count, 4)
        XCTAssertNil(defaults.object(forKey: "dictation.enabled"), "the switch is never copied")
        XCTAssertTrue(result.legacyWasEnabled)
        XCTAssertEqual(defaults.object(forKey: "dictation.migration.wasEnabled") as? Bool, true)
        XCTAssertEqual(defaults.string(forKey: "dictation.hotkey"), "rightOption")
        XCTAssertEqual(defaults.bool(forKey: "dictation.alwaysType"), true)
        XCTAssertEqual(defaults.string(forKey: "dictation.vaultPath"), "/old/vault")
        XCTAssertEqual(defaults.string(forKey: "dictation.engine"), "whisperKit")
        XCTAssertEqual(defaults.object(forKey: "dictation.migration.v1") as? Date, now)
    }

    func testNeverOverwritesAKeyAlreadySetInDesktop() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: "dictation.enabled")
        defaults.set("fn", forKey: "dictation.hotkey")
        let result = DictationMigration.migrateIfNeeded(
            into: defaults,
            reader: legacy([
                "dictation.enabled": true, "dictation.hotkey": "rightOption",
                "dictation.engine": "whisperKit",
            ]))
        XCTAssertEqual(result.keptExisting, ["dictation.hotkey"])
        XCTAssertEqual(result.copied, ["dictation.engine"])
        XCTAssertEqual(defaults.bool(forKey: "dictation.enabled"), false, "Desktop's own choice stays")
        XCTAssertEqual(defaults.string(forKey: "dictation.hotkey"), "fn")
        XCTAssertEqual(defaults.string(forKey: "dictation.engine"), "whisperKit")
    }

    func testRunsOnlyOnceAndLaterAgentChangesAreIgnored() {
        let defaults = makeDefaults()
        DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.engine": "whisperKit"]))
        defaults.removeObject(forKey: "dictation.engine")

        let second = DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.engine": "parakeet", "dictation.enabled": true]))
        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertTrue(second.copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: "dictation.engine"))
        XCTAssertNil(defaults.object(forKey: "dictation.enabled"))
        XCTAssertNil(defaults.object(forKey: "dictation.migration.wasEnabled"), "no second hint")
        XCTAssertFalse(second.legacyWasEnabled)
    }

    func testAMissingDomainCopiesNothingAndStillSetsTheMarker() {
        let defaults = makeDefaults()
        let result = DictationMigration.migrateIfNeeded(into: defaults, reader: FakeReader())
        XCTAssertEqual(result, DictationMigration.Result())
        XCTAssertNotNil(defaults.object(forKey: "dictation.migration.v1") as? Date)
        for key in DictationMigration.keys { XCTAssertNil(defaults.object(forKey: key), key) }
        XCTAssertNil(defaults.object(forKey: "dictation.migration.wasEnabled"))
        // Settings stay at their defaults.
        let again = DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.enabled": true]))
        XCTAssertTrue(again.alreadyMigrated)
    }

    func testOnlyTheAgentsDomainIsRead() {
        let defaults = makeDefaults()
        let reader = FakeReader(values: ["some.other.app": ["dictation.enabled": true]])
        let result = DictationMigration.migrateIfNeeded(into: defaults, reader: reader)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: "dictation.enabled"))
    }

    func testValuesOfTheWrongTypeOrUnknownCasesAreSkippedNotRepaired() {
        let defaults = makeDefaults()
        let result = DictationMigration.migrateIfNeeded(
            into: defaults,
            reader: legacy([
                "dictation.enabled": "yes", "dictation.hotkey": "leftShift",
                "dictation.alwaysType": "true", "dictation.vaultPath": 7, "dictation.engine": "cloud",
            ]))
        XCTAssertTrue(result.copied.isEmpty)
        for key in DictationMigration.keys { XCTAssertNil(defaults.object(forKey: key), key) }
    }

    /// An empty path meant "SYMDESK_VAULT" in the agent and means "the active vault" here: it
    /// carries no override, so it is not copied.
    func testAnEmptyVaultPathIsNotCopied() {
        let defaults = makeDefaults()
        let result = DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.vaultPath": "  "]))
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: "dictation.vaultPath"))
    }

    @MainActor
    func testMigratedSettingsAreWhatDictationSettingsReadsAndDictationStaysOff() {
        let defaults = makeDefaults()
        DictationMigration.migrateIfNeeded(
            into: defaults,
            reader: legacy(["dictation.enabled": true, "dictation.hotkey": "rightOption"]))
        let settings = DictationSettings(defaults: defaults)
        XCTAssertFalse(settings.isEnabled, "dictation was on in the agent; here it is off until the user says so")
        XCTAssertEqual(settings.hotkey, .rightOption)
        XCTAssertTrue(settings.migrationHintPending)
    }

    /// What the app launch reads for the menu bar item and the lifecycle: nothing is armed.
    func testAMigratedInstallHasNoMenuBarItemAndNoResidentApp() {
        let defaults = makeDefaults()
        DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.enabled": true]))
        let dictationEnabled = defaults.bool(forKey: DictationPreferenceKey.enabled)
        XCTAssertFalse(dictationEnabled)
        XCTAssertFalse(
            LifecyclePolicy.menuBarItemInserted(
                recordingActive: false, menuBarEnabled: false, dictationEnabled: dictationEnabled))
        XCTAssertEqual(
            LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                recordingActive: false, menuBarEnabled: false, dictationEnabled: dictationEnabled),
            LifecyclePolicy.systemDefaultTerminatesAfterLastWindowClosed)
    }

    func testTheMarkerOnlyAppearsWhenTheAgentHadDictationOnAndDesktopDoesNot() {
        // Agent off, or the key missing: no hint.
        for values: [String: Any] in [["dictation.enabled": false], ["dictation.engine": "parakeet"]] {
            let defaults = makeDefaults()
            let result = DictationMigration.migrateIfNeeded(into: defaults, reader: legacy(values))
            XCTAssertFalse(result.legacyWasEnabled)
            XCTAssertNil(defaults.object(forKey: "dictation.migration.wasEnabled"))
        }
        // Wrong type: skipped like every other bad value.
        let wrong = makeDefaults()
        XCTAssertFalse(
            DictationMigration.migrateIfNeeded(into: wrong, reader: legacy(["dictation.enabled": "yes"]))
                .legacyWasEnabled)
        // Desktop already has dictation on: nothing to offer.
        let on = makeDefaults()
        on.set(true, forKey: "dictation.enabled")
        let result = DictationMigration.migrateIfNeeded(
            into: on, reader: legacy(["dictation.enabled": true]))
        XCTAssertFalse(result.legacyWasEnabled)
        XCTAssertNil(on.object(forKey: "dictation.migration.wasEnabled"))
        XCTAssertEqual(on.bool(forKey: "dictation.enabled"), true)
    }

    @MainActor
    func testDismissingOrEnablingEndsTheHintForGood() {
        let defaults = makeDefaults()
        DictationMigration.migrateIfNeeded(
            into: defaults, reader: legacy(["dictation.enabled": true]))
        let settings = DictationSettings(defaults: defaults)
        XCTAssertTrue(settings.migrationHintPending)
        settings.dismissMigrationHint()
        XCTAssertFalse(settings.migrationHintPending)
        XCTAssertNil(defaults.object(forKey: "dictation.migration.wasEnabled"))
        XCTAssertFalse(DictationSettings(defaults: defaults).migrationHintPending, "gone after a relaunch")

        let other = makeDefaults()
        other.set(true, forKey: "dictation.migration.wasEnabled")
        let enabling = DictationSettings(defaults: other)
        XCTAssertTrue(enabling.migrationHintPending)
        enabling.isEnabled = true
        XCTAssertFalse(enabling.migrationHintPending, "turning it on answers the hint")
        XCTAssertNil(other.object(forKey: "dictation.migration.wasEnabled"))
    }

    /// Migrating twice through the host's own call changes nothing the second time.
    func testMigratingTwiceCopiesOnce() {
        let defaults = makeDefaults()
        let reader = legacy(["dictation.engine": "whisperKit", "dictation.enabled": true])
        let first = DictationMigration.migrateIfNeeded(into: defaults, reader: reader)
        let second = DictationMigration.migrateIfNeeded(into: defaults, reader: reader)
        XCTAssertEqual(first.copied, ["dictation.engine"])
        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertTrue(second.copied.isEmpty)
    }

    /// The test reader never touches real preferences; the live one only reads a domain that
    /// does not exist here.
    func testTheLiveReaderReturnsNilForAnUnknownDomain() {
        let reader = CFLegacyPreferencesReader()
        XCTAssertNil(reader.value(forKey: "dictation.enabled", domain: "dev.symaira.test.\(UUID().uuidString)"))
    }
}
