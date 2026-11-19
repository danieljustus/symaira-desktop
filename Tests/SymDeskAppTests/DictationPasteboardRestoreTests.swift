import AppKit
import SymDictationCore
import XCTest

@testable import SymDesk

/// Quitting inside the 0.4 s window after a paste must not leave the dictated text on the
/// clipboard. Everything here uses a private named pasteboard, never the general one.
@MainActor
final class DictationPasteboardRestoreTests: XCTestCase {
    private func makeBoard(initial: String) -> NSPasteboard {
        let board = NSPasteboard(name: NSPasteboard.Name("com.symaira.desktop.tests.\(UUID().uuidString)"))
        board.clearContents()
        board.setString(initial, forType: .string)
        addTeardownBlock { board.releaseGlobally() }
        return board
    }

    // MARK: - The policy

    func testThePolicyRestoresOnlyWhileTheClipboardStillHoldsOurWrite() {
        let original = ClipboardSnapshot(items: [["public.utf8-plain-text": Data("mine".utf8)]])
        XCTAssertEqual(
            PendingPasteboardRestore.snapshotToRestore(
                original: original, writtenChangeCount: 7, currentChangeCount: 7),
            original)
        XCTAssertNil(
            PendingPasteboardRestore.snapshotToRestore(
                original: original, writtenChangeCount: 7, currentChangeCount: 8),
            "someone else copied: their content wins")
        XCTAssertNil(
            PendingPasteboardRestore.snapshotToRestore(
                original: nil, writtenChangeCount: 7, currentChangeCount: 7))
        XCTAssertNil(
            PendingPasteboardRestore.snapshotToRestore(
                original: original, writtenChangeCount: nil, currentChangeCount: 7))
    }

    // MARK: - The system pasteboard

    func testAPendingPasteIsUndoneRightAway() {
        let board = makeBoard(initial: "mine")
        let system = SystemDictationPasteboard(pasteboard: board)
        _ = system.snapshot()
        _ = system.write(text: "dictated words")
        XCTAssertEqual(board.string(forType: .string), "dictated words")

        system.restoreIfPending()
        XCTAssertEqual(board.string(forType: .string), "mine")
    }

    func testNothingIsRestoredWhenNothingWasPasted() {
        let board = makeBoard(initial: "mine")
        let system = SystemDictationPasteboard(pasteboard: board)
        system.restoreIfPending()
        XCTAssertEqual(board.string(forType: .string), "mine")
    }

    func testAClipboardTheUserChangedInTheMeantimeIsLeftAlone() {
        let board = makeBoard(initial: "mine")
        let system = SystemDictationPasteboard(pasteboard: board)
        _ = system.snapshot()
        _ = system.write(text: "dictated words")
        board.clearContents()
        board.setString("copied by the user", forType: .string)

        system.restoreIfPending()
        XCTAssertEqual(board.string(forType: .string), "copied by the user")
    }

    func testTwoOverlappingPastesBringBackTheOriginalClipboard() {
        let board = makeBoard(initial: "mine")
        let system = SystemDictationPasteboard(pasteboard: board)
        _ = system.snapshot()
        _ = system.write(text: "first dictation")
        // The inserter carries the original over and writes again without a new snapshot.
        _ = system.write(text: "second dictation")

        system.restoreIfPending()
        XCTAssertEqual(board.string(forType: .string), "mine", "not the first dictation")
    }

    func testARegularRestoreClearsThePendingState() {
        let board = makeBoard(initial: "mine")
        let system = SystemDictationPasteboard(pasteboard: board)
        let original = system.snapshot()
        _ = system.write(text: "dictated words")
        system.restore(original)
        XCTAssertEqual(board.string(forType: .string), "mine")

        board.clearContents()
        board.setString("something newer", forType: .string)
        system.restoreIfPending()
        XCTAssertEqual(board.string(forType: .string), "something newer")
    }
}
