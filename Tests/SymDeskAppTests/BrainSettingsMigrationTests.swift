import Foundation
import SymairaTheme
import SymairaUpdateCheck
import XCTest

@testable import SymDesk

/// One-time copy of the old Symaira Brain app's settings into Desktop's defaults
/// (module plan section 4). Desktop's defaults are path-backed and isolated
/// (`IsolatedWorld`), the Brain domain is a fake reader, and the executable check
/// runs against real files in a temporary folder. The real `com.symaira.brain`
/// domain is only ever read, and a test proves it is left as it was.
final class BrainSettingsMigrationTests: XCTestCase {
    private var worlds: [IsolatedWorld] = []

    override func tearDown() {
        for world in worlds { world.cleanUp() }
        worlds = []
        super.tearDown()
    }

    // MARK: - Fixtures

    /// Answers from a dictionary and remembers every domain it was asked about.
    private final class FakeReader: LegacyPreferencesReading, @unchecked Sendable {
        let values: [String: Any]
        private(set) var domainsAsked: Set<String> = []
        init(_ values: [String: Any]) { self.values = values }
        func value(forKey key: String, domain: String) -> Any? {
            domainsAsked.insert(domain)
            return domain == "com.symaira.brain" ? values[key] : nil
        }
    }

    private func makeWorld() throws -> IsolatedWorld {
        let world = try IsolatedWorld()
        worlds.append(world)
        return world
    }

    private func executable(in world: IsolatedWorld, mode: Int = 0o755) throws -> String {
        let folder = try world.folder("brain-bin")
        let url = folder.appending(path: "symbrain")
        try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url.resolvingSymlinksInPath().path
    }

    private let now = Date(timeIntervalSince1970: 2_000)

    private func run(
        _ values: [String: Any], world: IsolatedWorld, defaults: UserDefaults
    ) -> BrainSettingsMigration.Result {
        BrainSettingsMigration.migrateIfNeeded(
            into: defaults, reader: FakeReader(values), home: world.home.path, now: now)
    }

    // MARK: - The mapping

    func testTheMappingIsTheOneInTheModulePlan() {
        XCTAssertEqual(BrainSettingsMigration.legacyDomain, "com.symaira.brain")
        XCTAssertEqual(BrainSettingsMigration.markerKey, "brain.migration.v1")
        XCTAssertEqual(AgentsPreferenceKey.binaryPathOverride, "brain.binaryPathOverride")
        XCTAssertEqual(AgentsPreferenceKey.syncDryRun, "brain.syncDryRun")
        XCTAssertEqual(DeskPreferenceKey.appearance, "symdesk.appearance")
        XCTAssertEqual(DeskUpdatePolicy.preferencePrefix + ".autoCheckEnabled", "com.symaira.desktop.autoCheckEnabled")
    }

    // MARK: - binaryPathOverride

    func testAnExecutableOverrideIsCopiedToTheDesktopKey() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let path = try executable(in: world)
        let result = run(["binaryPathOverride": path], world: world, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), path)
        XCTAssertTrue(result.copied.contains("brain.binaryPathOverride"))
        XCTAssertTrue(result.dropped.isEmpty)
        XCTAssertNil(defaults.object(forKey: "binaryPathOverride"), "no Brain-named key is written")
    }

    func testANonExecutableOverrideIsDroppedAndNamedInTheNotice() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let path = try executable(in: world, mode: 0o644)
        let result = run(["binaryPathOverride": path], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "brain.binaryPathOverride"))
        XCTAssertEqual(result.dropped.map(\.legacyKey), ["binaryPathOverride"])
        XCTAssertTrue(result.noticeLines.contains { $0.contains(path) }, "the notice names the dropped path")
        XCTAssertEqual(BrainSettingsMigration.pendingNotice(in: defaults), result.noticeLines)
    }

    func testAMissingFileAndAFolderAreDropped() throws {
        let world = try makeWorld()
        let folder = try world.folder("somewhere").resolvingSymlinksInPath().path
        for path in [folder + "/gone/symbrain", folder] {
            let defaults = try makeWorld().defaults()
            let result = run(["binaryPathOverride": path], world: world, defaults: defaults)
            XCTAssertNil(defaults.object(forKey: "brain.binaryPathOverride"), path)
            XCTAssertEqual(result.dropped.map(\.legacyKey), ["binaryPathOverride"], path)
        }
    }

    func testAnEmptyOrNonTextOverrideIsIgnoredWithoutAnEntryInTheNotice() throws {
        let world = try makeWorld()
        for value: Any in ["", "   ", 42] {
            let defaults = try makeWorld().defaults()
            let result = run(["binaryPathOverride": value], world: world, defaults: defaults)
            XCTAssertNil(defaults.object(forKey: "brain.binaryPathOverride"))
            XCTAssertTrue(result.dropped.isEmpty, "\(value)")
        }
    }

    func testATildeOverrideIsCheckedAgainstTheGivenHome() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let bin = world.home.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let file = bin.appending(path: "symbrain")
        try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        _ = run(["binaryPathOverride": "~/bin/symbrain"], world: world, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), "~/bin/symbrain")
    }

    // MARK: - syncDryRun

    func testAStoredTrueDryRunIsCopied() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["syncDryRun": true], world: world, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "brain.syncDryRun") as? Bool, true)
        XCTAssertTrue(result.copied.contains("brain.syncDryRun"))
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults))
    }

    func testAStoredFalseDryRunIsNotCarriedOverAndTheAppSaysItStartsInDryRun() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["syncDryRun": false], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "brain.syncDryRun"), "a live setting never carries over")
        XCTAssertTrue(AgentsPreferenceKey.isSyncDryRun(in: defaults), "the app starts in dry run")
        XCTAssertEqual(result.dropped.map(\.legacyKey), ["syncDryRun"])
        XCTAssertTrue(result.noticeLines.contains { $0.contains("Dry Run") && $0.contains("live") })
    }

    func testTheNoticeSaysThatSyncStartsInDryRunWheneverItIsShown() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["syncDryRun": true], world: world, defaults: defaults)
        XCTAssertTrue(result.noticeLines.contains { $0.contains("Dry Run") })
    }

    func testTheNewKeyOfTheRepoBuildOfTheOldAppFollowsTheSameRule() throws {
        // The old app built from this repository (since A2.4) stores Dry Run as
        // `brain.syncDryRun` in the Brain domain; the released app used `syncDryRun`.
        let world = try makeWorld()
        let trueDefaults = world.defaults()
        _ = run(["brain.syncDryRun": true], world: world, defaults: trueDefaults)
        XCTAssertEqual(trueDefaults.object(forKey: "brain.syncDryRun") as? Bool, true)

        let falseDefaults = try makeWorld().defaults()
        _ = run(["brain.syncDryRun": false], world: world, defaults: falseDefaults)
        XCTAssertNil(falseDefaults.object(forKey: "brain.syncDryRun"))

        // Any stored false wins: a true in one key never hides a false in the other.
        let mixed = try makeWorld().defaults()
        _ = run(["syncDryRun": false, "brain.syncDryRun": true], world: world, defaults: mixed)
        XCTAssertNil(mixed.object(forKey: "brain.syncDryRun"))
    }

    func testADryRunValueThatIsNotABooleanIsIgnored() throws {
        let world = try makeWorld()
        for value: Any in ["true", "yes", 0] {
            let defaults = try makeWorld().defaults()
            _ = run(["syncDryRun": value], world: world, defaults: defaults)
            XCTAssertNil(defaults.object(forKey: "brain.syncDryRun"), "\(value)")
        }
    }

    func testTheSyncFolderIsNeverMigrated() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        _ = run(["brain.syncProjectDirectory": "/Users/someone/project", "syncDryRun": true], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "brain.syncProjectDirectory"))
        XCTAssertNil(AgentsPreferenceKey.storedSyncProjectDirectory(in: defaults))
    }

    // MARK: - Appearance

    func testTheAppearanceIsCopiedWhenDesktopHasNone() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["symbrain_appearance": "light"], world: world, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "light")
        XCTAssertTrue(result.copied.contains("symdesk.appearance"))
        XCTAssertEqual(SymairaAppearance(rawValue: defaults.string(forKey: "symdesk.appearance") ?? ""), .light)
    }

    func testAnAppearanceAlreadySetInDesktopWins() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        defaults.set("dark", forKey: "symdesk.appearance")
        let result = run(["symbrain_appearance": "light"], world: world, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "dark")
        XCTAssertEqual(result.keptExisting, ["symdesk.appearance"])
        XCTAssertFalse(result.copied.contains("symdesk.appearance"))
    }

    func testAnUnknownAppearanceIsNotCopied() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        _ = run(["symbrain_appearance": "sepia"], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "symdesk.appearance"))
    }

    // MARK: - Update preferences

    func testTheCheckOnLaunchChoiceIsCopiedToTheKeyTheUpdateModelReads() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["com.symaira.brain.autoCheckEnabled": true], world: world, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "com.symaira.desktop.autoCheckEnabled") as? Bool, true)
        XCTAssertTrue(result.copied.contains("com.symaira.desktop.autoCheckEnabled"))
        let store = UserDefaultsAutoUpdatePreferenceStore(
            keyPrefix: DeskUpdatePolicy.preferencePrefix, defaults: defaults)
        XCTAssertTrue(store.autoCheckEnabled, "the model's preference store sees the copied value")
    }

    func testAStoredFalseCheckOnLaunchIsCopiedAsFalse() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        _ = run(["com.symaira.brain.autoCheckEnabled": false], world: world, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "com.symaira.desktop.autoCheckEnabled") as? Bool, false)
    }

    func testTheSkippedBrainTagIsDropped() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["com.symaira.brain.updateSkippedTag": "v0.9.0"], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: DeskUpdatePolicy.skippedTagKey))
        XCTAssertNil(defaults.object(forKey: "com.symaira.brain.updateSkippedTag"))
        XCTAssertEqual(result.dropped.map(\.legacyKey), ["com.symaira.brain.updateSkippedTag"])
    }

    func testTheSceneStorageDestinationIsNotMigrated() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        _ = run(["brain.destination": "memory", "syncDryRun": true], world: world, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "brain.destination"))
    }

    // MARK: - Marker

    func testTheMarkerIsADateAndAMigratedDomainIsNotReadAgain() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let first = run(["syncDryRun": true], world: world, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "brain.migration.v1") as? Date, now)
        XCTAssertFalse(first.alreadyMigrated)

        defaults.removeObject(forKey: "brain.syncDryRun")
        let reader = FakeReader(["syncDryRun": true, "symbrain_appearance": "dark"])
        let second = BrainSettingsMigration.migrateIfNeeded(
            into: defaults, reader: reader, home: world.home.path, now: now.addingTimeInterval(60))
        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertTrue(reader.domainsAsked.isEmpty, "a migrated install does not read the Brain domain")
        XCTAssertNil(defaults.object(forKey: "brain.syncDryRun"))
        XCTAssertNil(defaults.object(forKey: "symdesk.appearance"))
        XCTAssertEqual(defaults.object(forKey: "brain.migration.v1") as? Date, now, "the marker keeps its first date")
    }

    func testNoBrainKeysSetTheMarkerSilently() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let result = run(["unrelated": "x", "brain.destination": "memory"], world: world, defaults: defaults)
        XCTAssertFalse(result.foundSettings)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertTrue(result.noticeLines.isEmpty)
        XCTAssertNil(BrainSettingsMigration.pendingNotice(in: defaults))
        XCTAssertNotNil(defaults.object(forKey: "brain.migration.v1") as? Date)
        let written = defaults.persistentDomain(forName: world.defaultsDomain) ?? [:]
        XCTAssertEqual(Set(written.keys), ["brain.migration.v1"], "only the marker is written")
    }

    func testRemovingTheMarkerRunsAgainWithoutOverwritingWhatTheUserSetSince() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let path = try executable(in: world)
        let other = try executable(in: world)
        let values: [String: Any] = [
            "binaryPathOverride": path, "symbrain_appearance": "light",
            "syncDryRun": true, "com.symaira.brain.autoCheckEnabled": true,
        ]
        _ = run(values, world: world, defaults: defaults)

        // The user changes things in Desktop, then removes the marker (the way back).
        defaults.set(other, forKey: "brain.binaryPathOverride")
        defaults.set("dark", forKey: "symdesk.appearance")
        defaults.set(false, forKey: "brain.syncDryRun")
        defaults.set(false, forKey: "com.symaira.desktop.autoCheckEnabled")
        defaults.removeObject(forKey: "brain.migration.v1")

        let again = run(values, world: world, defaults: defaults)
        XCTAssertFalse(again.alreadyMigrated)
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), other)
        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "dark")
        XCTAssertEqual(defaults.object(forKey: "brain.syncDryRun") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "com.symaira.desktop.autoCheckEnabled") as? Bool, false)
        XCTAssertTrue(again.copied.isEmpty)
        XCTAssertEqual(
            Set(again.keptExisting),
            ["brain.binaryPathOverride", "symdesk.appearance", "brain.syncDryRun", "com.symaira.desktop.autoCheckEnabled"])
        XCTAssertNotNil(defaults.object(forKey: "brain.migration.v1") as? Date, "the marker is set again")
    }

    func testAnExistingDesktopKeyIsNeverOverwrittenForAnyOfTheCopiedKeys() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let path = try executable(in: world)
        let mine = "/my/own/symbrain"
        defaults.set(mine, forKey: "brain.binaryPathOverride")
        defaults.set(false, forKey: "brain.syncDryRun")
        defaults.set("dark", forKey: "symdesk.appearance")
        defaults.set(false, forKey: "com.symaira.desktop.autoCheckEnabled")
        let result = run(
            [
                "binaryPathOverride": path, "syncDryRun": true, "symbrain_appearance": "light",
                "com.symaira.brain.autoCheckEnabled": true,
            ], world: world, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: "brain.binaryPathOverride"), mine)
        XCTAssertEqual(defaults.object(forKey: "brain.syncDryRun") as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "dark")
        XCTAssertEqual(defaults.object(forKey: "com.symaira.desktop.autoCheckEnabled") as? Bool, false)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertTrue(result.dropped.isEmpty, "an unused value is kept-existing, not dropped")
    }

    // MARK: - Notice

    func testTheNoticeSaysWhatWasCopiedAndWhatWasDroppedAndWhy() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let path = try executable(in: world, mode: 0o644)
        let result = run(
            [
                "binaryPathOverride": path, "syncDryRun": false, "symbrain_appearance": "dark",
                "com.symaira.brain.autoCheckEnabled": true, "com.symaira.brain.updateSkippedTag": "v1.0.0",
            ], world: world, defaults: defaults)
        let text = result.noticeLines.joined(separator: "\n")
        XCTAssertTrue(text.contains("Appearance"), text)
        XCTAssertTrue(text.contains("Check on Launch"), text)
        XCTAssertTrue(text.contains(path), text)
        XCTAssertTrue(text.contains("not executable") || text.contains("executable"), text)
        XCTAssertTrue(text.contains("Dry Run"), text)
        XCTAssertTrue(text.contains("skipped"), text)
        XCTAssertEqual(BrainSettingsMigration.pendingNotice(in: defaults), result.noticeLines)
    }

    func testDismissingTheNoticeRemovesItForGood() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        _ = run(["syncDryRun": false], world: world, defaults: defaults)
        XCTAssertNotNil(BrainSettingsMigration.pendingNotice(in: defaults))
        BrainSettingsMigration.dismissNotice(in: defaults)
        XCTAssertNil(BrainSettingsMigration.pendingNotice(in: defaults))
        XCTAssertNotNil(defaults.object(forKey: "brain.migration.v1") as? Date, "dismissing keeps the marker")
    }

    @MainActor
    func testTheBannerModelShowsThePendingNoticeAndDismissingEndsIt() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let model = BrainMigrationNoticeModel(defaults: defaults)
        XCTAssertNil(model.lines, "nothing pending, nothing shown")

        let result = run(["syncDryRun": false], world: world, defaults: defaults)
        let shown = BrainMigrationNoticeModel(defaults: defaults)
        XCTAssertEqual(shown.lines, result.noticeLines)
        shown.dismiss()
        XCTAssertNil(shown.lines)
        XCTAssertNil(BrainMigrationNoticeModel(defaults: defaults).lines, "a new launch shows nothing")
    }

    // MARK: - The Brain domain is only read

    func testOnlyTheBrainDomainIsAskedAndDesktopDefaultsHoldTheOnlyWrites() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let reader = FakeReader(["syncDryRun": true, "symbrain_appearance": "dark"])
        _ = BrainSettingsMigration.migrateIfNeeded(
            into: defaults, reader: reader, home: world.home.path, now: now)
        XCTAssertEqual(reader.domainsAsked, ["com.symaira.brain"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: world.defaultsPlist.path)
            || defaults.persistentDomain(forName: world.defaultsDomain) != nil)
    }

    func testTheRealBrainDomainIsLeftExactlyAsItWas() throws {
        let world = try makeWorld()
        let defaults = world.defaults()
        let keys = [
            "binaryPathOverride", "syncDryRun", "brain.syncDryRun", "symbrain_appearance",
            "com.symaira.brain.autoCheckEnabled", "com.symaira.brain.updateSkippedTag",
            "brain.migration.v1", "brain.migration.notice", "brain.binaryPathOverride",
        ]
        func snapshot() -> [String: String] {
            var out: [String: String] = [:]
            for key in keys {
                out[key] = CFPreferencesCopyAppValue(key as CFString, "com.symaira.brain" as CFString)
                    .map { String(describing: $0) } ?? "<unset>"
            }
            out["<keys>"] = (CFPreferencesCopyKeyList(
                "com.symaira.brain" as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String])?
                .sorted().joined(separator: ",") ?? "<none>"
            return out
        }
        let before = snapshot()
        // The live reader (read-only) into isolated Desktop defaults, whatever the real Mac holds.
        BrainSettingsMigration.migrateIfNeeded(
            into: defaults, reader: CFLegacyPreferencesReader(), home: world.home.path, now: now)
        XCTAssertEqual(snapshot(), before, "the migration only reads the Brain domain")
        XCTAssertNotNil(defaults.object(forKey: "brain.migration.v1") as? Date)
    }
}
