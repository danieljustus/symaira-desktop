import Foundation
import XCTest
@testable import SymDeskMobile

/// One App Group only: every shared store and the share inbox use the group
/// that the old app already had. No test touches a real group container.
final class MobileAppGroupTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "symaira.group.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testGroupIDIsTheExistingOne() {
        XCTAssertEqual(MobileAppGroup.groupID, "group.com.symaira.desktop.ios")
        XCTAssertEqual(MobileAppActionStore.suiteName, MobileAppGroup.groupID)
        XCTAssertEqual(MobileRecentsStore.suiteName, MobileAppGroup.groupID)
    }

    func testSharedStoreReadsOnlyItsOwnSuite() {
        defaults.set("pending", forKey: "symdesk.mobile.pending-action.v1")
        let suite = UserDefaults(suiteName: "\(name).other")!
        suite.set("foreign", forKey: "symdesk.mobile.pending-action.v1")
        defer { suite.removePersistentDomain(forName: "\(name).other") }

        XCTAssertEqual(MobileAppGroupStore.object(forKey: "symdesk.mobile.pending-action.v1", in: defaults) as? String,
                       "pending")
        XCTAssertNil(MobileAppGroupStore.object(forKey: "symdesk.mobile.missing", in: defaults))
    }
}
