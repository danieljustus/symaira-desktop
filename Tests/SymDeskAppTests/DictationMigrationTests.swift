import SymDictationCore
import XCTest

@testable import SymDesk

/// One-time copy of the dictation settings from the Meet agent's defaults domain.
final class DictationMigrationTests: XCTestCase {
    private struct FakeReader: LegacyPreferencesReading {
        var values: [String: [String: Any]] = [:]
        func value(forKey key: String, domain: String) -> Any? { values[domain]?[key] }
    }

    private func makeDefaults() -> UserDefaults {
        let name = "dictation-migration-\(UUID().uuidString)"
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
            ["dictation.enabled", "dictation.hotkey", "dictation.alwaysType", "dictation.vaultPath", "dictation.engine"])
    }

    func testCopiesEveryKeyAndSetsTheMarker() {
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
        XCTAssertEqual(defaults.bool(forKey: "dictation.enabled"), true)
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
        XCTAssertEqual(result.keptExisting.sorted(), ["dictation.enabled", "dictation.hotkey"])
        XCTAssertEqual(result.copied, ["dictation.engine"])
        XCTAssertEqual(defaults.bool(forKey: "dictation.enabled"), false)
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
    }

    func testAMissingDomainCopiesNothingAndStillSetsTheMarker() {
        let defaults = makeDefaults()
        let result = DictationMigration.migrateIfNeeded(into: defaults, reader: FakeReader())
        XCTAssertEqual(result, DictationMigration.Result())
        XCTAssertNotNil(defaults.object(forKey: "dictation.migration.v1") as? Date)
        for key in DictationMigration.keys { XCTAssertNil(defaults.object(forKey: key), key) }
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
    func testMigratedSettingsAreWhatDictationSettingsReads() {
        let defaults = makeDefaults()
        DictationMigration.migrateIfNeeded(
            into: defaults,
            reader: legacy(["dictation.enabled": true, "dictation.hotkey": "rightOption"]))
        let settings = DictationSettings(defaults: defaults)
        XCTAssertTrue(settings.isEnabled)
        XCTAssertEqual(settings.hotkey, .rightOption)
    }

    /// The test reader never touches real preferences; the live one only reads a domain that
    /// does not exist here.
    func testTheLiveReaderReturnsNilForAnUnknownDomain() {
        let reader = CFLegacyPreferencesReader()
        XCTAssertNil(reader.value(forKey: "dictation.enabled", domain: "dev.symaira.test.\(UUID().uuidString)"))
    }
}
