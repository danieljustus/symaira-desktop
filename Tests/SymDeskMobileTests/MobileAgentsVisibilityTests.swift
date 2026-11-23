import Foundation
import XCTest
@testable import SymDeskMobile

/// Visibility rule of the Settings ▸ Agents row (package A3): hidden by
/// default, shown only for `agents.areaMode == on`. Every test uses its own
/// defaults suite and removes it afterwards; the real standard domain is never
/// read or written.
final class MobileAgentsVisibilityTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "com.symaira.desktop.ios.tests.agents-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    func testKeyMatchesTheMacOSSpelling() {
        XCTAssertEqual(MobileAgentsPreference.areaModeKey, "agents.areaMode")
    }

    func testRowIsAbsentByDefault() {
        XCTAssertNil(defaults.object(forKey: MobileAgentsPreference.areaModeKey))
        XCTAssertFalse(MobileAgentsPreference.isAgentsVisible(in: defaults))
        XCTAssertFalse(MobileAgentsPreference.isAgentsVisible(rawMode: nil))
    }

    func testRowIsPresentForOn() {
        defaults.set("on", forKey: MobileAgentsPreference.areaModeKey)
        XCTAssertTrue(MobileAgentsPreference.isAgentsVisible(in: defaults))
    }

    func testRowIsAbsentForOtherValues() {
        for value in ["automatic", "off", "", "ON", "On", "true", "yes", "1", " on", "on "] {
            defaults.set(value, forKey: MobileAgentsPreference.areaModeKey)
            XCTAssertFalse(
                MobileAgentsPreference.isAgentsVisible(in: defaults),
                "value \"\(value)\" must not show the Agents row"
            )
        }
    }

    func testNonStringValueHidesTheRow() {
        defaults.set(true, forKey: MobileAgentsPreference.areaModeKey)
        XCTAssertFalse(MobileAgentsPreference.isAgentsVisible(in: defaults))
        defaults.set(1, forKey: MobileAgentsPreference.areaModeKey)
        XCTAssertFalse(MobileAgentsPreference.isAgentsVisible(in: defaults))
    }

    func testRemovingTheValueHidesTheRowAgain() {
        defaults.set("on", forKey: MobileAgentsPreference.areaModeKey)
        XCTAssertTrue(MobileAgentsPreference.isAgentsVisible(in: defaults))
        defaults.removeObject(forKey: MobileAgentsPreference.areaModeKey)
        XCTAssertFalse(MobileAgentsPreference.isAgentsVisible(in: defaults))
    }
}
