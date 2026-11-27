import Foundation
import XCTest
@testable import SymDeskMobile

/// N1 on iOS: the explicit launch step runs at most once per process and the
/// read-only `connection()` helper never re-attempts a denied copy.
final class MobileServerConnectionTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "symaira.mobile-server.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        MobileServerConfig.resetMigrationForTesting()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private final class CountingStore: ServerTokenStoring, @unchecked Sendable {
        private let box = InMemoryServerTokenStore.Box()
        private let lock = NSLock()
        private(set) var legacyReads = 0
        private(set) var newReads = 0
        var legacyError: Error?

        func readToken(service: String, account: String) throws -> String? {
            lock.lock()
            defer { lock.unlock() }
            let item = InMemoryServerTokenStore.Item(service: service, account: account)
            if service == ServerTokenMigration.legacyIOSService {
                legacyReads += 1
                if let legacyError { throw legacyError }
                return box.items[item]
            }
            newReads += 1
            return box.items[item]
        }

        func saveToken(_ token: String, service: String, account: String) throws {
            lock.lock()
            defer { lock.unlock() }
            box.items[InMemoryServerTokenStore.Item(service: service, account: account)] = token
        }

        func deleteToken(service: String, account: String) {
            lock.lock()
            defer { lock.unlock() }
            box.items.removeValue(forKey: InMemoryServerTokenStore.Item(service: service, account: account))
        }
    }

    func testDeniedMigrationIsAttemptedOnceAndConnectionCallsNeverRetry() {
        let store = CountingStore()
        store.legacyError = ServerTokenStoreError.denied
        defaults.set("https://vault.example.test", forKey: "symdesk.mobile.server-url.v1")

        let first = MobileServerConfig.migrateTokenIfNeeded(store: store, defaults: defaults)
        XCTAssertTrue(first.denied)
        XCTAssertEqual(store.legacyReads, 1)

        let second = MobileServerConfig.migrateTokenIfNeeded(store: store, defaults: defaults)
        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertEqual(store.legacyReads, 1, "a second launch step in this process must not retry")

        for _ in 0..<5 {
            XCTAssertNil(MobileServerConfig.connection(store: store, defaults: defaults))
        }
        XCTAssertEqual(store.legacyReads, 1, "connection() must not migrate")
        XCTAssertEqual(store.newReads, 6, "one read came from the launch step; five from connection()")
    }
}
