import Foundation
import XCTest
@testable import SymDeskCore

/// Keychain token migration uses the in-memory seam only. The real keychain
/// is never read or written by these tests.
final class ServerTokenMigrationTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "symaira.keychain.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func item(_ service: String) -> InMemoryServerTokenStore.Item {
        InMemoryServerTokenStore.Item(
            service: service, account: ServerTokenMigration.account)
    }

    func testCopiesLegacyTokenKeepsOldItemAndSetsMarker() {
        let box = InMemoryServerTokenStore.Box()
        box.items[item(ServerTokenMigration.legacyMacService)] = "legacy-token"
        let store = InMemoryServerTokenStore(box: box)

        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: store, defaults: defaults)

        XCTAssertTrue(result.copied)
        XCTAssertEqual(box.items[item(ServerTokenMigration.newMacService)], "legacy-token")
        XCTAssertEqual(box.items[item(ServerTokenMigration.legacyMacService)], "legacy-token")
        XCTAssertNotNil(defaults.object(forKey: ServerTokenMigration.markerKey))
    }

    func testNewTokenWinsAndLegacyIsNotOverwritten() {
        let box = InMemoryServerTokenStore.Box()
        box.items[item(ServerTokenMigration.legacyMacService)] = "old"
        box.items[item(ServerTokenMigration.newMacService)] = "new"
        let store = InMemoryServerTokenStore(box: box)

        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: store, defaults: defaults)

        XCTAssertTrue(result.keptExisting)
        XCTAssertFalse(result.copied)
        XCTAssertEqual(box.items[item(ServerTokenMigration.newMacService)], "new")
    }

    func testMissingLegacyTokenReportsReentry() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyIOSService,
            newService: ServerTokenMigration.newIOSService,
            store: InMemoryServerTokenStore(), defaults: defaults)

        XCTAssertTrue(result.needsReentry)
        XCTAssertFalse(result.copied)
    }

    func testMigrationRunsOnce() {
        let box = InMemoryServerTokenStore.Box()
        box.items[item(ServerTokenMigration.legacyMacService)] = "legacy-token"
        let store = InMemoryServerTokenStore(box: box)
        let args = (
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService
        )
        _ = ServerTokenMigration.migrateIfNeeded(
            legacyService: args.legacyService, newService: args.newService,
            store: store, defaults: defaults)
        box.items.removeValue(forKey: item(ServerTokenMigration.newMacService))

        let second = ServerTokenMigration.migrateIfNeeded(
            legacyService: args.legacyService, newService: args.newService,
            store: store, defaults: defaults)

        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertNil(box.items[item(ServerTokenMigration.newMacService)])
    }
}
