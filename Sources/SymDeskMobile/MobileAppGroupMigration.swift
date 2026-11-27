import Foundation

/// Combined read view over the new and legacy suites. Writes always go to the
/// new suite; a read falls back to the old one until the one-time copy ran
/// (or when the new container is not yet provisioned).
enum MobileAppGroupStore {
    static func object(forKey key: String, in defaults: UserDefaults) -> Any? {
        if let value = defaults.object(forKey: key) { return value }
        return UserDefaults(suiteName: MobileAppGroupMigration.legacyGroupID)?
            .object(forKey: key)
    }
}

/// The iOS app keeps membership in both App Groups for one release. Writes
/// go to `group.com.symaira.ios`; reads fall back to the old group, and this
/// one-time copy moves the share inbox and the small preference keys into
/// the new container. The old container is never deleted, so a rollback to
/// the earlier build still sees its own data.
enum MobileAppGroupMigration {
    static let newGroupID = "group.com.symaira.ios"
    static let legacyGroupID = "group.com.symaira.desktop.ios"
    static let markerKey = "symaira.appgroup.migration.v1"

    struct Result: Equatable, Sendable {
        var alreadyMigrated = false
        var copiedKeys: [String] = []
        var keptExisting: [String] = []
        var copiedFiles: [String] = []
        var skippedFiles: [String] = []
    }

    static func defaults(
        suiteName: String = newGroupID
    ) -> UserDefaults? {
        UserDefaults(suiteName: suiteName)
    }

    @discardableResult
    static func migrateIfNeeded(
        newDefaults: UserDefaults? = defaults(),
        legacyDefaults: UserDefaults? = defaults(suiteName: legacyGroupID),
        containerURL: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        fileManager: FileManager = .default,
        now: Date = Date()
    ) -> Result {
        var result = Result()
        guard let newDefaults, let legacyDefaults else { return result }
        guard newDefaults.object(forKey: markerKey) == nil else {
            result.alreadyMigrated = true
            return result
        }
        defer { newDefaults.set(now, forKey: markerKey) }

        for key in legacyDefaults.dictionaryRepresentation().keys.sorted()
        where key != markerKey {
            guard let value = legacyDefaults.object(forKey: key) else { continue }
            if newDefaults.object(forKey: key) != nil {
                result.keptExisting.append(key)
            } else {
                newDefaults.set(value, forKey: key)
                result.copiedKeys.append(key)
            }
        }

        guard let legacyContainer = containerURL(legacyGroupID),
              let newContainer = containerURL(newGroupID) else { return result }
        let legacyInbox = legacyContainer.appendingPathComponent("ShareInbox", isDirectory: true)
        let newInbox = newContainer.appendingPathComponent("ShareInbox", isDirectory: true)
        guard let names = try? fileManager.contentsOfDirectory(atPath: legacyInbox.path) else { return result }
        for name in names {
            let source = legacyInbox.appendingPathComponent(name)
            let destination = newInbox.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            guard !fileManager.fileExists(atPath: destination.path) else { continue }
            do {
                try fileManager.createDirectory(at: newInbox, withIntermediateDirectories: true)
                try fileManager.copyItem(at: source, to: destination)
                result.copiedFiles.append(name)
            } catch {
                result.skippedFiles.append(name)
            }
        }
        return result
    }
}
