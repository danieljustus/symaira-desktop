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

    func testShownAfterMarkedUpgradeUntilDismissed() {
        let summary = FirstLaunchNotice.MigrationSummary(defaultsCopied: ["symdesk.appearance"])
        FirstLaunchNotice.markLaunched(in: defaults, summary: summary)
        XCTAssertTrue(FirstLaunchNotice.shouldShow(in: defaults))
        let lines = try? XCTUnwrap(FirstLaunchNotice.pendingLines(in: defaults))
        XCTAssertTrue(lines?.contains { $0.contains("permissions") } == true)
        XCTAssertTrue(lines?.contains { $0.contains("Shortcuts") } == true)
        XCTAssertTrue(lines?.contains { $0.contains("login items") } == true)

        FirstLaunchNotice.dismiss(in: defaults)
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults))
    }

    func testFreshInstallNeverShowsTheUpgradeNotice() {
        FirstLaunchNotice.markLaunched(in: defaults)
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults),
                       "a fresh install has nothing to explain, so no banner")
        XCTAssertNil(FirstLaunchNotice.pendingLines(in: defaults))
    }

    func testTheUpgradeNoticeNeverClaimsDocumentsOrAnUnverifiedTokenCopy() {
        let summary = FirstLaunchNotice.MigrationSummary(
            defaultsCopied: ["symdesk.appearance"], tokenNeedsReentry: true, tokenDenied: true)
        let text = FirstLaunchNotice.lines(for: summary).joined(separator: "\n").lowercased()
        XCTAssertFalse(text.contains("documents"), "documents stay on disk; nothing was copied")
        XCTAssertFalse(text.contains("were carried over"), "only per-item results may be claimed")
        XCTAssertFalse(text.contains("token was copied"), "a denied token was not copied")
        XCTAssertTrue(text.contains("enter it again"), "the re-entry hint is surfaced")
        XCTAssertTrue(text.contains("dismissed"), "a denied prompt is named")
    }

    func testTheNoticeNamesOnlyTheItemsThatWereMigrated() {
        let summary = FirstLaunchNotice.MigrationSummary(
            defaultsCopied: ["a", "b"], defaultsKept: ["c"],
            brainCopied: ["brain.syncDryRun"], tokenKeptExisting: true)
        let text = FirstLaunchNotice.lines(for: summary).joined(separator: "\n")
        XCTAssertTrue(text.contains("copied: 2 key(s)"))
        XCTAssertTrue(text.contains("kept: 1 key(s)"))
        XCTAssertTrue(text.contains("Former Brain settings were copied: 1 key(s)."))
        XCTAssertTrue(text.contains("server token already in Symaira was kept"))
        XCTAssertFalse(text.contains("Dictation preferences were copied"))
        XCTAssertFalse(text.contains("server token was copied from the previous app"))
    }

    func testDismissIsIdempotent() {
        FirstLaunchNotice.markLaunched(
            in: defaults, summary: FirstLaunchNotice.MigrationSummary(tokenCopied: true))
        FirstLaunchNotice.dismiss(in: defaults)
        FirstLaunchNotice.dismiss(in: defaults)
        XCTAssertFalse(FirstLaunchNotice.shouldShow(in: defaults))
    }
}
