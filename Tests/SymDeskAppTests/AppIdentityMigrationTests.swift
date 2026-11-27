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
}
