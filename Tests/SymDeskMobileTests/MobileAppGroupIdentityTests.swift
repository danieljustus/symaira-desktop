import Foundation
import XCTest
@testable import SymDeskMobile

/// Daniel's 2026-11-27 decision: the renamed iOS targets keep the existing
/// App Group only. This test reads the shipped entitlements file, not a copy.
final class MobileAppGroupIdentityTests: XCTestCase {
    private func sourceRoot() throws -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // SymDeskMobileTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // worktree root
    }

    func testEntitlementsListOnlyTheLegacyAppGroupAndBothKeychainGroups() throws {
        let plist = try String(contentsOf: try sourceRoot()
            .appendingPathComponent("Sources/SymDeskMobile/AppGroup.entitlements"), encoding: .utf8)
        XCTAssertTrue(plist.contains("<string>group.com.symaira.desktop.ios</string>"))
        XCTAssertFalse(plist.contains("<string>group.com.symaira.ios</string>"),
                       "the new group is not provisioned: it must not appear in entitlements")
        XCTAssertTrue(plist.contains("<string>$(AppIdentifierPrefix)com.symaira.desktop.ios</string>"),
                       "the old keychain item needs an explicit legacy access group")
        XCTAssertTrue(plist.contains("<string>$(AppIdentifierPrefix)com.symaira.ios</string>"))
    }

    func testShareInboxUsesTheExistingGroup() {
        XCTAssertEqual(MobileShareInbox.appGroupID, "group.com.symaira.desktop.ios")
    }

    func testNewKeychainGroupComesFirstSoNewItemsUseIt() throws {
        let plist = try String(contentsOf: try sourceRoot()
            .appendingPathComponent("Sources/SymDeskMobile/AppGroup.entitlements"), encoding: .utf8)
        let newGroup = try XCTUnwrap(plist.range(of: "$(AppIdentifierPrefix)com.symaira.ios</string>")?.lowerBound)
        let legacyGroup = try XCTUnwrap(plist.range(of: "$(AppIdentifierPrefix)com.symaira.desktop.ios</string>")?.lowerBound)
        XCTAssertLessThan(newGroup, legacyGroup,
                          "the first keychain-access-group is the default for new items")
    }
}
