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

    func testMissingLegacyTokenIsADefinitiveNothingToCopy() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyIOSService,
            newService: ServerTokenMigration.newIOSService,
            store: InMemoryServerTokenStore(), defaults: defaults)

        XCTAssertFalse(result.needsReentry)
        XCTAssertFalse(result.copied)
        XCTAssertNotNil(defaults.object(forKey: ServerTokenMigration.markerKey))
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

    // MARK: - I2: a failed or denied migration must not burn its marker

    private struct FailingStore: ServerTokenStoring {
        let failure: ServerTokenStoreError
        func readToken(service: String, account: String) throws -> String? {
            if case .failed = failure, service == ServerTokenMigration.newMacService { return nil }
            if case .failed = failure, service == ServerTokenMigration.legacyMacService { return "legacy-token" }
            throw failure
        }
        func saveToken(_ token: String, service: String, account: String) throws {
            throw ServerTokenStoreError.failed("save")
        }
        func deleteToken(service: String, account: String) {}
    }

    func testReadErrorDoesNotSetMarkerSoThePromptCanBeRetried() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: FailingStore(failure: .failed("new-service read")), defaults: defaults)

        XCTAssertTrue(result.needsReentry)
        XCTAssertTrue(result.failed)
        XCTAssertFalse(result.denied)
        XCTAssertNil(defaults.object(forKey: ServerTokenMigration.markerKey),
                     "a read error is not a definitive 'nothing to copy'")
    }

    func testDeniedKeychainReadDoesNotSetMarker() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: FailingStore(failure: .denied), defaults: defaults)

        XCTAssertTrue(result.needsReentry)
        XCTAssertTrue(result.denied)
        XCTAssertNil(defaults.object(forKey: ServerTokenMigration.markerKey),
                     "a dismissed system prompt must come back on the next launch")
        XCTAssertEqual(ServerTokenMigration.reentryHint.contains("Enter it again"), true)
    }

    func testSaveErrorDoesNotSetMarkerAndKeepsTheOldToken() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: FailingStore(failure: .failed("save")), defaults: defaults)

        XCTAssertTrue(result.needsReentry)
        XCTAssertTrue(result.failed)
        XCTAssertNil(defaults.object(forKey: ServerTokenMigration.markerKey),
                     "a failed write leaves the migration retryable")
    }

    func testDefinitiveNothingToCopySetsTheMarkerWithoutAReentryHint() {
        let result = ServerTokenMigration.migrateIfNeeded(
            legacyService: ServerTokenMigration.legacyMacService,
            newService: ServerTokenMigration.newMacService,
            store: InMemoryServerTokenStore(), defaults: defaults)

        XCTAssertFalse(result.copied)
        XCTAssertFalse(result.needsReentry, "a fresh install is not a failed migration")
        XCTAssertNotNil(defaults.object(forKey: ServerTokenMigration.markerKey))
    }
}
