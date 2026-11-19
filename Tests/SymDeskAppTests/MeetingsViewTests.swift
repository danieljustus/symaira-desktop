import XCTest

@testable import SymDesk

/// Meetings screen logic that needs no running view. The recording flow itself
/// is covered by `MeetingRecorderTests`; the rule that the screen can only
/// reveal the flow, never start a capture, by `RecordingIsolationTests`.
final class MeetingsViewTests: XCTestCase {
    func testEmptyStateOnlyAfterASuccessfulLoadWithNothingToShow() {
        func empty(
            loaded: Bool = true, imported: Int = 0, failures: Int = 0, available: Int = 0,
            availableError: Bool = false, panel: Bool = false
        ) -> Bool {
            MeetingsView.libraryIsEmpty(
                loaded: loaded, importedCount: imported, failureCount: failures,
                availableCount: available, hasAvailableError: availableError, panelVisible: panel)
        }

        XCTAssertTrue(empty())
        XCTAssertFalse(empty(loaded: false), "loading or a failed load is not empty")
        XCTAssertFalse(empty(imported: 1))
        XCTAssertFalse(empty(failures: 1), "an unreadable file must stay visible")
        XCTAssertFalse(empty(available: 1))
        XCTAssertFalse(empty(availableError: true), "an unreachable source is an error, not empty")
        XCTAssertFalse(empty(panel: true), "the recording panel replaces the empty state")
    }

    func testRetrievalTimestampFormattingDoesNotInventEpochDate() {
        XCTAssertNotEqual(
            RetrievalStatusView.formatTimestamp("2026-08-28T10:00:00Z"),
            "unknown"
        )
        XCTAssertEqual(
            RetrievalStatusView.formatTimestamp("not-a-timestamp"),
            "not-a-timestamp"
        )
        XCTAssertEqual(RetrievalStatusView.formatTimestamp(nil), "unknown")
    }
}
