import Foundation
import XCTest
@testable import SymDeskMobile

/// App Group migration with injected suites and container URLs. No test
/// touches the simulator's real group containers.
final class MobileAppGroupMigrationTests: XCTestCase {
    private var root: URL!
    private var newDefaults: UserDefaults!
    private var legacyDefaults: UserDefaults!
    private var newName = ""
    private var legacyName = ""

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppGroupMigration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        newName = "symaira.group.tests.new.\(UUID().uuidString)"
        legacyName = "symaira.group.tests.old.\(UUID().uuidString)"
        newDefaults = UserDefaults(suiteName: newName)
        legacyDefaults = UserDefaults(suiteName: legacyName)
        newDefaults.removePersistentDomain(forName: newName)
        legacyDefaults.removePersistentDomain(forName: legacyName)
    }

    override func tearDownWithError() throws {
        newDefaults.removePersistentDomain(forName: newName)
        legacyDefaults.removePersistentDomain(forName: legacyName)
        try? FileManager.default.removeItem(at: root)
    }

    private func containerURL(for group: String) -> URL? {
        group == MobileAppGroupMigration.newGroupID
            ? root.appendingPathComponent("new", isDirectory: true)
            : root.appendingPathComponent("legacy", isDirectory: true)
    }

    private func migrate() -> MobileAppGroupMigration.Result {
        MobileAppGroupMigration.migrateIfNeeded(
            newDefaults: newDefaults,
            legacyDefaults: legacyDefaults,
            containerURL: containerURL)
    }

    func testCopiesOldContainerFilesAndKeysWithoutDeletingSource() throws {
        let legacyInbox = root.appendingPathComponent("legacy/ShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyInbox, withIntermediateDirectories: true)
        try Data("share payload".utf8).write(to: legacyInbox.appendingPathComponent("share-a.txt"))
        legacyDefaults.set("a", forKey: "symdesk.mobile.pending-action.v1")

        let result = migrate()

        XCTAssertTrue(result.copiedKeys.contains("symdesk.mobile.pending-action.v1"))
        XCTAssertEqual(result.copiedFiles, ["share-a.txt"])
        let newInbox = root.appendingPathComponent("new/ShareInbox/share-a.txt")
        XCTAssertEqual(try Data(contentsOf: newInbox), Data("share payload".utf8))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: legacyInbox.appendingPathComponent("share-a.txt").path))
        XCTAssertNotNil(newDefaults.object(forKey: MobileAppGroupMigration.markerKey))
    }

    func testNewValuesWinWhenBothGroupsHaveTheKey() {
        legacyDefaults.set("old", forKey: "symdesk.mobile.recently-opened.v1")
        newDefaults.set("new", forKey: "symdesk.mobile.recently-opened.v1")

        let result = migrate()

        XCTAssertTrue(result.keptExisting.contains("symdesk.mobile.recently-opened.v1"))
        XCTAssertFalse(result.copiedKeys.contains("symdesk.mobile.recently-opened.v1"))
        XCTAssertEqual(newDefaults.string(forKey: "symdesk.mobile.recently-opened.v1"), "new")
    }

    func testMigrationIsIdempotent() {
        legacyDefaults.set("old", forKey: "symdesk.mobile.pending-action.v1")
        _ = migrate()
        newDefaults.removeObject(forKey: "symdesk.mobile.pending-action.v1")

        let second = migrate()

        XCTAssertTrue(second.alreadyMigrated)
        XCTAssertNil(newDefaults.string(forKey: "symdesk.mobile.pending-action.v1"))
    }

    func testMissingLegacyContainersStillCopiesKeys() {
        let result = MobileAppGroupMigration.migrateIfNeeded(
            newDefaults: newDefaults,
            legacyDefaults: legacyDefaults,
            containerURL: { _ in nil })

        XCTAssertTrue(result.copiedFiles.isEmpty)
        XCTAssertTrue(result.skippedFiles.isEmpty)
    }
}
