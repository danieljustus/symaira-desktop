import Foundation
import Security
import SymairaKeychain

/// A keychain seam. Production uses `KeychainServerTokenStore`; tests inject an
/// in-memory store so no test ever reads the real login keychain.
public protocol ServerTokenStoring: Sendable {
    func readToken(service: String, account: String) throws -> String?
    func saveToken(_ token: String, service: String, account: String) throws
    func deleteToken(service: String, account: String)
}

/// The one product change that cannot be a rename in place: keychain items
/// keep the service they were written under. The macOS item is copied from
/// the old service into the new one after a one-time marker; the old item is
/// deliberately kept (rollback and older builds). On iOS the item's access
/// group belongs to the old app ID, so a copy may be impossible: `needsReentry`
/// is reported and the UI shows a token re-entry hint.
public enum ServerTokenMigration {
    public static let account = "self-hosted-token"
    public static let legacyMacService = "com.symaira.desktop.server"
    public static let legacyIOSService = "com.symaira.desktop.ios.server"
    public static let newMacService = "com.symaira.server"
    public static let newIOSService = "com.symaira.ios.server"
    public static let markerKey = "symaira.keychain.migration.v1"

    public struct Result: Equatable, Sendable {
        public var alreadyMigrated = false
        public var copied = false
        public var keptExisting = false
        public var needsReentry = false

        public init() {}
    }

    /// - Parameters:
    ///   - legacyService: the service of the installed earlier build.
    ///   - newService: the service the renamed build reads.
    ///   - store: injectable keychain seam.
    ///   - defaults: only used for the one-time marker.
    @discardableResult
    public static func migrateIfNeeded(
        legacyService: String,
        newService: String,
        store: some ServerTokenStoring,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> Result {
        var result = Result()
        guard defaults.object(forKey: markerKey) == nil else {
            result.alreadyMigrated = true
            return result
        }
        defer { defaults.set(now, forKey: markerKey) }
        // A token already in the new service wins; the old one is not touched.
        if let current = try? store.readToken(service: newService, account: account),
           !current.isEmpty
        {
            result.keptExisting = true
            return result
        }
        guard let legacy = try? store.readToken(service: legacyService, account: account),
              !legacy.isEmpty
        else {
            result.needsReentry = true
            return result
        }
        do {
            try store.saveToken(legacy, service: newService, account: account)
            result.copied = true
        } catch {
            // An iOS access group can reject the write. Report the re-entry
            // hint instead of losing the marker: re-running would repeat a
            // prompt on every launch.
            result.needsReentry = true
        }
        return result
    }
}

/// Production keychain adapter: the same generic-password item layout that
/// `SymairaKeychain` already used, now addressed by both service names.
public struct KeychainServerTokenStore: ServerTokenStoring {
    public init() {}

    private var storage: SymairaKeychainStorage {
        #if os(macOS)
        .loginKeychain
        #else
        .dataProtection
        #endif
    }

    public func readToken(service: String, account: String) throws -> String? {
        try SymairaKeychain(service: service, storage: storage).read(key: account)
    }

    public func saveToken(_ token: String, service: String, account: String) throws {
        _ = try SymairaKeychain(service: service, storage: storage).save(token, key: account)
    }

    public func deleteToken(service: String, account: String) {
        SymairaKeychain(service: service, storage: storage).delete(key: account)
    }
}

/// An in-memory adapter for tests and for the migration's own dry-run checks.
public struct InMemoryServerTokenStore: ServerTokenStoring {
    public struct Item: Hashable, Sendable {
        public let service: String
        public let account: String

        public init(service: String, account: String) {
            self.service = service
            self.account = account
        }
    }

    public final class Box: @unchecked Sendable {
        public var items: [Item: String] = [:]
        public init() {}
    }

    private let box: Box

    public init(box: Box = Box()) {
        self.box = box
    }

    public var storedItems: [Item: String] { box.items }

    public func readToken(service: String, account: String) throws -> String? {
        box.items[Item(service: service, account: account)]
    }

    public func saveToken(_ token: String, service: String, account: String) throws {
        box.items[Item(service: service, account: account)] = token
    }

    public func deleteToken(service: String, account: String) {
        box.items.removeValue(forKey: Item(service: service, account: account))
    }
}
