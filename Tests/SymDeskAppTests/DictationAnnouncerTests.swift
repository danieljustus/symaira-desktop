import SymDictationCore
import XCTest

@testable import SymDesk

/// The floating panels never take focus, so VoiceOver would not hear them (A11Y-2). The
/// announcer decides what is said; posting it is one line in the presenter.
final class DictationAnnouncerTests: XCTestCase {
    func testListeningTranscribingNoticeAndCardAreSpokenOnce() {
        var announcer = DictationAnnouncer()
        XCTAssertEqual(announcer.announcement(for: .recording(.pushToTalk)), "Listening")
        XCTAssertEqual(
            announcer.announcement(for: .recording(.handsFree)),
            "Hands-free dictation. Tap the key to finish.")
        XCTAssertEqual(announcer.announcement(for: .processing), "Transcribing")
        XCTAssertEqual(
            announcer.announcement(for: .notice("Nothing was recognised.")), "Nothing was recognised.")
        XCTAssertEqual(
            announcer.announcement(for: .card("The text stays available here.")),
            "The text stays available here.")
    }

    func testTextThatWasInsertedIsAnnouncedAfterTheIndicatorSettles() {
        var announcer = DictationAnnouncer()
        _ = announcer.announcement(for: .recording(.pushToTalk))
        _ = announcer.announcement(for: .processing)
        XCTAssertNil(announcer.announcement(for: .hidden), "nothing yet: a notice may follow")
        XCTAssertEqual(announcer.settle(), "Dictation inserted")
        XCTAssertNil(announcer.settle(), "said once")
    }

    func testANoticeOrCardAfterTheIndicatorHidesReplacesTheInsertedAnnouncement() {
        var announcer = DictationAnnouncer()
        _ = announcer.announcement(for: .processing)
        _ = announcer.announcement(for: .hidden)
        XCTAssertEqual(announcer.announcement(for: .notice("Nothing was recognised.")), "Nothing was recognised.")
        XCTAssertNil(announcer.settle())

        _ = announcer.announcement(for: .processing)
        _ = announcer.announcement(for: .card("Text."))
        _ = announcer.announcement(for: .hidden)
        XCTAssertNil(announcer.settle(), "the card was the outcome")
    }

    func testCancellingIsNeverAnnouncedAsInserted() {
        var announcer = DictationAnnouncer()
        _ = announcer.announcement(for: .processing)
        _ = announcer.announcement(for: .cancelRequested)
        _ = announcer.announcement(for: .hidden)
        XCTAssertNil(announcer.settle())

        // A recording that ends before any transcription (too short, cancelled) says nothing.
        _ = announcer.announcement(for: .recording(.pushToTalk))
        _ = announcer.announcement(for: .hidden)
        XCTAssertNil(announcer.settle())
    }

    func testTheNextDictationStartsClean() {
        var announcer = DictationAnnouncer()
        _ = announcer.announcement(for: .processing)
        _ = announcer.announcement(for: .hidden)
        _ = announcer.announcement(for: .recording(.pushToTalk))
        XCTAssertNil(announcer.settle(), "a new recording replaces the pending outcome")
    }

    func testTheWordsHaveNoDashes() {
        var announcer = DictationAnnouncer()
        let spoken = [
            announcer.announcement(for: .recording(.pushToTalk)),
            announcer.announcement(for: .recording(.handsFree)),
            announcer.announcement(for: .processing),
        ].compactMap { $0 }
        _ = announcer.announcement(for: .hidden)
        let inserted = announcer.settle() ?? ""
        for text in spoken + [inserted] {
            XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"), text)
            XCTAssertFalse(text.isEmpty)
        }
    }
}
