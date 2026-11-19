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

    /// Review I3: `symdesk meeting available` lists only recordings whose
    /// transcription job has completed, so the copy must not say a fresh
    /// recording shows up in the import list. Since D3c-app the app transcribes on this Mac,
    /// so it must not say it cannot either.
    func testRecordingCopyDoesNotPromiseAnImmediateImportRow() {
        let copy = [RecordingCopy.savedMessage, RecordingCopy.libraryEmptyMessage]
        for text in copy {
            XCTAssertFalse(text.contains("appears under"), text)
            XCTAssertFalse(text.contains("already holds"), text)
            XCTAssertFalse(text.contains("Import Existing SymMeet Meeting"), text)
            XCTAssertFalse(text.contains("not available in the app"), text)
            XCTAssertFalse(text.contains("later package"), text)
        }
        XCTAssertTrue(RecordingCopy.savedMessage.contains("saved"))
        XCTAssertTrue(RecordingCopy.savedMessage.contains("transcribed"))
        XCTAssertTrue(RecordingCopy.savedMessage.contains("Transcribe"), "names the action")
        XCTAssertTrue(RecordingCopy.savedMessage.contains("on this Mac"))
        XCTAssertTrue(RecordingCopy.libraryEmptyMessage.contains("transcribed"))
    }

    /// A recording that waits for transcription keeps the list from reading as empty.
    func testAWaitingRecordingIsNotAnEmptyLibrary() {
        XCTAssertFalse(
            MeetingsView.libraryIsEmpty(
                loaded: true, importedCount: 0, failureCount: 0, availableCount: 0,
                hasAvailableError: false, panelVisible: false, untranscribedCount: 1))
        XCTAssertTrue(
            MeetingsView.libraryIsEmpty(
                loaded: true, importedCount: 0, failureCount: 0, availableCount: 0,
                hasAvailableError: false, panelVisible: false, untranscribedCount: 0))
    }

    func testLeftoverNoticeNamesTheCountAndPromisesNoDeletion() {
        let one = MeetingsView.leftoverNoticeMessage(count: 1)
        let three = MeetingsView.leftoverNoticeMessage(count: 3)
        XCTAssertTrue(one.contains("A recording"))
        XCTAssertTrue(three.contains("3 recordings"))
        for text in [one, three] {
            XCTAssertTrue(text.contains("nothing was deleted or imported"), text)
            XCTAssertTrue(text.contains("Finder"), text)
            XCTAssertFalse(text.contains(".."), text)
        }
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
