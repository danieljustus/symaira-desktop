import Foundation
import XCTest
@testable import SymDesk

/// One-time defaults migration: fresh, old-only, both-exist, idempotent.
/// Every suite is unique and removed in teardown; no real preference domain
/// is touched.
@MainActor
final class AppIdentityMigrationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "symaira.identity.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func reader(_ domains: [String: [String: Any]]) -> InMemoryLegacyDefaultsReader {
        InMemoryLegacyDefaultsReader(domains: domains)
    }

    func testFreshInstallCopiesNothingAndSetsMarker() {
        let result = AppIdentityMigration.migrateIfNeeded(into: defaults, reader: reader([:]))

        XCTAssertFalse(result.alreadyMigrated)
        XCTAssertTrue(result.copied.isEmpty)
        XCTAssertNotNil(defaults.object(forKey: AppIdentityMigration.markerKey))
        XCTAssertNil(AppIdentityMigration.pendingNotice(in: defaults))
    }

    func testOldOnlyDomainIsCopiedWithDomainPrefixRemapped() {
        let legacy = [
            "symdesk.server.url.v1": "https://vault.example.test",
            "com.symaira.desktop.updateSkippedTag": "0.12.0",
            "symdesk.appearance": "dark",
        ]
        let result = AppIdentityMigration.migrateIfNeeded(
            into: defaults,
            reader: reader([AppIdentityMigration.legacyDomain: legacy]))

        XCTAssertEqual(result.copied.sorted(), [
            "com.symaira.updateSkippedTag", "symdesk.appearance", "symdesk.server.url.v1",
        ])
        XCTAssertEqual(defaults.string(forKey: "com.symaira.updateSkippedTag"), "0.12.0")
        XCTAssertEqual(defaults.string(forKey: "symdesk.server.url.v1"), "https://vault.example.test")
        XCTAssertNotNil(defaults.object(forKey: AppIdentityMigration.markerKey))
        XCTAssertNotNil(AppIdentityMigration.pendingNotice(in: defaults))
    }

    func testBothExistKeepsNewValueWithoutOverwriting() {
        defaults.set("new", forKey: "symdesk.appearance")
        let result = AppIdentityMigration.migrateIfNeeded(
            into: defaults,
            reader: reader([AppIdentityMigration.legacyDomain: ["symdesk.appearance": "old"]]))

        XCTAssertEqual(result.keptExisting, ["symdesk.appearance"])
        XCTAssertFalse(result.copied.contains("symdesk.appearance"))
        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "new")
    }

    func testMigrationIsIdempotentAfterMarker() {
        let old = reader([AppIdentityMigration.legacyDomain: ["symdesk.appearance": "old"]])
        _ = AppIdentityMigration.migrateIfNeeded(into: defaults, reader: old)
        let second = AppIdentityMigration.migrateIfNeeded(into: defaults, reader: old)

        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertTrue(second.copied.isEmpty)
    }

    func testNoticeDismissalIsPermanentUntilMarkerRemoved() {
        _ = AppIdentityMigration.migrateIfNeeded(
            into: defaults,
            reader: reader([AppIdentityMigration.legacyDomain: ["symdesk.appearance": "dark"]]))
        XCTAssertNotNil(AppIdentityMigration.pendingNotice(in: defaults))
        AppIdentityMigration.dismissNotice(in: defaults)
        XCTAssertNil(AppIdentityMigration.pendingNotice(in: defaults))
        XCTAssertTrue(AppIdentityMigration.migrateIfNeeded(
            into: defaults, reader: reader([:])).alreadyMigrated)
    }

    // MARK: - C1: the production reader must read the current user's domain

    func testCFPreferencesReaderReadsTheCurrentUsersThrowawayDomain() throws {
        let domain = "symaira.identity.cfprobe.\(UUID().uuidString)"
        let key = "symdesk.server.url.v1"
        let value = "https://cfprobe.example.test"
        CFPreferencesSetValue(key as CFString, value as CFPropertyList, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        CFPreferencesAppSynchronize(domain as CFString)
        defer {
            CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesAppSynchronize(domain as CFString)
        }

        let reader = CFPreferencesReader()
        let keys = try XCTUnwrap(reader.keys(in: domain),
                                 "CFPreferencesCopyKeyList must read ~/Library/Preferences for the current user")
        XCTAssertTrue(keys.contains(key))
        XCTAssertEqual(reader.value(forKey: key, domain: domain) as? String, value)
    }

    func testRealCFPreferencesReaderCopiesAThrowawayUserDomainEndToEnd() {
        let domain = "symaira.identity.e2e.\(UUID().uuidString)"
        let suite = "symaira.identity.e2e.defaults.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let legacyKeys = [
            "symdesk.server.url.v1": "https://user-prefs.example.test",
            "com.symaira.desktop.updateSkippedTag": "0.12.0",
        ]
        for (key, value) in legacyKeys {
            CFPreferencesSetValue(key as CFString, value as CFPropertyList, domain as CFString,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        }
        CFPreferencesAppSynchronize(domain as CFString)
        defer {
            for key in legacyKeys.keys {
                CFPreferencesSetValue(key as CFString, nil, domain as CFString,
                                      kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            CFPreferencesAppSynchronize(domain as CFString)
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(domain).plist")
            if FileManager.default.fileExists(atPath: plist.path) {
                try? FileManager.default.removeItem(at: plist)
            }
            defaults.removePersistentDomain(forName: suite)
        }

        let result = AppIdentityMigration.migrateIfNeeded(
            into: defaults, legacyDomain: domain, reader: CFPreferencesReader())

        XCTAssertEqual(result.copied.sorted(), [
            "com.symaira.updateSkippedTag", "symdesk.server.url.v1",
        ])
        XCTAssertEqual(defaults.string(forKey: "symdesk.server.url.v1"), "https://user-prefs.example.test")
        XCTAssertNotNil(defaults.object(forKey: AppIdentityMigration.markerKey))
        XCTAssertNotNil(AppIdentityMigration.pendingNotice(in: defaults))
    }

    func testUnreadableDomainDoesNotSetTheMarkerAndRetriesNextLaunch() {
        let reader = InMemoryLegacyDefaultsReader(
            domains: [AppIdentityMigration.legacyDomain: ["symdesk.appearance": "dark"]],
            unreadable: [AppIdentityMigration.legacyDomain])

        let first = AppIdentityMigration.migrateIfNeeded(into: defaults, reader: reader)

        XCTAssertTrue(first.domainUnavailable)
        XCTAssertTrue(first.copied.isEmpty)
        XCTAssertNil(defaults.object(forKey: AppIdentityMigration.markerKey))
        let second = AppIdentityMigration.migrateIfNeeded(
            into: defaults,
            reader: InMemoryLegacyDefaultsReader(domains: [AppIdentityMigration.legacyDomain: ["symdesk.appearance": "dark"]]))
        XCTAssertEqual(second.copied, ["symdesk.appearance"])
    }

    // MARK: - I1: identity must precede Brain and Dictation

    func testStartupRunsIdentityCopyBeforeBrainAndDictationMigrations() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let root = testFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let main = try String(contentsOf: root.appendingPathComponent("Sources/SymDeskApp/main.swift"), encoding: .utf8)
        let identity = try XCTUnwrap(main.range(of: "AppIdentityMigration.migrateIfNeeded()")?.lowerBound)
        let brain = try XCTUnwrap(main.range(of: "BrainSettingsMigration.migrateIfNeeded()")?.lowerBound)
        let dictation = try XCTUnwrap(main.range(of: "DictationMigration.migrateIfNeeded()")?.lowerBound)
        XCTAssertLessThan(identity, brain, "Desktop values must win over stale Brain values")
        XCTAssertLessThan(identity, dictation, "Desktop values must win over stale Meet values")
    }

    func testRealDesktopValuesWinWhenIdentityCopyPrecedesStaleBrainValues() {
        let legacy: [String: [String: Any]] = [
            AppIdentityMigration.legacyDomain: [
                "symdesk.appearance": "dark",
                "com.symaira.desktop.autoCheckEnabled": true,
            ],
        ]
        _ = AppIdentityMigration.migrateIfNeeded(into: defaults, reader: InMemoryLegacyDefaultsReader(domains: legacy))
        let brain = BrainSettingsMigration.migrateIfNeeded(
            into: defaults,
            reader: StaleBrainReader(),
            home: NSTemporaryDirectory(),
            now: Date(timeIntervalSince1970: 2000))

        XCTAssertEqual(defaults.string(forKey: "symdesk.appearance"), "dark")
        XCTAssertTrue(defaults.bool(forKey: "com.symaira.autoCheckEnabled"))
        XCTAssertTrue(brain.copied.contains("com.symaira.autoCheckEnabled") == false)
    }

    private struct StaleBrainReader: BrainPreferencesReading {
        func value(forKey key: String, domain: String) -> Any? {
            guard domain == BrainSettingsMigration.legacyDomain else { return nil }
            switch key {
            case "symbrain_appearance": return "light"
            case "com.symaira.brain.autoCheckEnabled": return false
            default: return nil
            }
        }
    }
}
