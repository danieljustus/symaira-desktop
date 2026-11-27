import Foundation
import XCTest
@testable import SymDesk

/// The first-launch hint is shown once, never asks for a permission, and
/// stays dismissed until the marker is cleared.
@MainActor
final class FirstLaunchNoticeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        suiteName = "symaira.first-launch.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testNotShownBeforeFirstMarkedLaunch() {
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults))
    }

    func testShownAfterMarkedLaunchUntilDismissed() {
        FirstLaunchNotice.markLaunched(in: defaults)
        XCTAssertTrue(FirstLaunchNotice.shouldShow(in: defaults))
        XCTAssertTrue(FirstLaunchNotice.lines.contains { $0.contains("permissions") })
        XCTAssertTrue(FirstLaunchNotice.lines.contains { $0.contains("Shortcuts") })
        XCTAssertTrue(FirstLaunchNotice.lines.contains { $0.contains("login items") })

        FirstLaunchNotice.dismiss(in: defaults)
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults))
    }

    func testDismissIsIdempotent() {
        FirstLaunchNotice.markLaunched(in: defaults)
        FirstLaunchNotice.dismiss(in: defaults)
        FirstLaunchNotice.dismiss(in: defaults)
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults))
    }
}
