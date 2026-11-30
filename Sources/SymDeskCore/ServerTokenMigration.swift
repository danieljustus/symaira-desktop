import Foundation
import Security
import SymairaKeychain

/// Errors from a keychain store that the migration can classify. A denied
/// read (user dismissed the system prompt) is retryable and must never burn
/// the one-time marker.
public enum ServerTokenStoreError: Error, Equatable, Sendable {
    case denied
    case failed(String)
}

/// A keychain seam. Production uses `KeychainServerTokenStore`; tests inject an
/// in-memory store so no test ever reads the real login keychain.
public protocol ServerTokenStoring: Sendable {
    func readToken(service: String, account: String) throws -> String?
    func saveToken(_ token: String, service: String, account: String) throws
    func deleteToken(service: String, account: String)
}

/// A process-lifetime guard for the launch-time token copy. It lives in the
/// shared migration file so both macOS and iOS compile it. A failed or denied
/// copy is never retried by `connection()`; a later process may try again.
public final class ServerTokenMigrationOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = false

    public init() {}

    @discardableResult
    public func attemptOnce(_ operation: () -> ServerTokenMigration.Result) -> ServerTokenMigration.Result? {
        lock.lock()
        defer { lock.unlock() }
        guard !attempted else { return nil }
        attempted = true
        return operation()
    }

    #if DEBUG
    public func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        attempted = false
    }
    #endif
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
        /// The user must enter the token again (no item, inaccessible item,
        /// failed write). Shown as a hint in the first-launch notice and the
        /// connect sheet.
        public var needsReentry = false
        /// A system prompt was dismissed or refused: retry on a later launch.
        public var denied = false
        /// A read or write failed for a reason other than "no item": retry.
        public var failed = false
        /// The failure was found past the new-service read, i.e. an old token
        /// or its keychain prompt was actually involved. A transient error on
        /// a fresh install has no such evidence and must not show an upgrade
        /// banner (M5).
        public var hadUpgradeEvidence = false

        public init() {}
    }

    /// The user-facing re-entry hint, only for a result that actually failed.
    public static let reentryHint = "The server token was not carried over. "
        + "Enter it again in Connect server so Symaira can reach your server."

    private static func isDenied(_ error: Error) -> Bool {
        if case .denied? = error as? ServerTokenStoreError { return true }
        guard case .readFailed(let status)? = error as? SymairaKeychainError else { return false }
        return [errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed].contains(status)
    }

    private static func recordFailure(_ error: Error, in result: inout Result) {
        result.needsReentry = true
        result.failed = true
        result.denied = isDenied(error)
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
        defaults: any PreferenceKeyValueStoring = UserDefaults.standard,
        now: Date = Date()
    ) -> Result {
        var result = Result()
        guard defaults.object(forKey: markerKey) == nil else {
            result.alreadyMigrated = true
            return result
        }
        // A token already in the new service wins. A failed read here is a
        // reason to retry, not a reason to skip the legacy item.
        do {
            if let current = try store.readToken(service: newService, account: account),
               !current.isEmpty
            {
                result.keptExisting = true
                defaults.set(now, forKey: markerKey)
                return result
            }
        } catch {
            recordFailure(error, in: &result)
            return result
        }

        // Reaching this point means the new service was readable but had no
        // token: any failure from here on involves the old, renamed item.
        result.hadUpgradeEvidence = true
        let legacy: String?
        do {
            legacy = try store.readToken(service: legacyService, account: account)
        } catch {
            recordFailure(error, in: &result)
            return result
        }
        guard let legacy, !legacy.isEmpty else {
            // A definitive "nothing to copy": there is no prompt to retry.
            defaults.set(now, forKey: markerKey)
            return result
        }
        do {
            try store.saveToken(legacy, service: newService, account: account)
            result.copied = true
            defaults.set(now, forKey: markerKey)
        } catch {
            recordFailure(error, in: &result)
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
