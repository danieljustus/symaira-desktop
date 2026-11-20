import XCTest

@testable import SymDesk

/// The `isInserted` setter of the menu bar item must not write on a no-op:
/// SwiftUI calls it with `false` on every reconcile of an item that is not
/// inserted, and a write (even of the same value) re-evaluates the `App` body.
/// This is defence in depth against that write loop. It is not the CPU fix:
/// the measured spin (A2.3 review) came from focused scene values, and the
/// setter guard alone still spun at 88-97 % (`docs/one-app/screens.md`, "CPU spin").
final class MenuBarSetterTests: XCTestCase {
    private func write(inserted: Bool, recording: Bool = false, dictation: Bool = false, current: Bool) -> Bool? {
        LifecyclePolicy.menuBarSettingWrite(
            inserted: inserted, recordingActive: recording, dictationEnabled: dictation, current: current)
    }

    func testNoWriteWhenTheSettingIsAlreadyOffAndSwiftUIReportsNotInserted() {
        XCTAssertNil(write(inserted: false, current: false), "the default state: a write here is the loop")
    }

    func testNoWriteWhileARecordingKeepsTheItem() {
        XCTAssertNil(write(inserted: false, recording: true, current: true))
        XCTAssertNil(write(inserted: false, recording: true, current: false))
    }

    func testNoWriteWhileDictationKeepsTheItem() {
        XCTAssertNil(write(inserted: false, dictation: true, current: true))
        XCTAssertNil(write(inserted: false, dictation: true, current: false))
        XCTAssertNil(write(inserted: false, recording: true, dictation: true, current: true))
    }

    func testAGenuineRemovalTurnsTheSettingOff() {
        XCTAssertEqual(write(inserted: false, current: true), false)
    }

    func testAnInsertedItemWritesNothing() {
        for current in [false, true] {
            XCTAssertNil(write(inserted: true, current: current))
            XCTAssertNil(write(inserted: true, recording: true, dictation: true, current: current))
        }
    }

    /// The loop itself: every write re-triggers a reconcile that calls the
    /// setter again. With the guard the chain ends after at most one write.
    func testAReconcileLoopSettlesAfterAtMostOneWrite() {
        for (recording, dictation, start) in [
            (false, false, false), (false, false, true), (true, false, true), (false, true, false),
        ] {
            var setting = start
            var writes = 0
            for _ in 0..<1000 {
                // One reconcile: the item is inserted iff the policy says so.
                let inserted = LifecyclePolicy.menuBarItemInserted(
                    recordingActive: recording, menuBarEnabled: setting, dictationEnabled: dictation)
                guard
                    let next = LifecyclePolicy.menuBarSettingWrite(
                        inserted: inserted, recordingActive: recording, dictationEnabled: dictation,
                        current: setting)
                else { continue }
                setting = next
                writes += 1
            }
            XCTAssertLessThanOrEqual(writes, 1, "recording=\(recording) dictation=\(dictation) start=\(start)")
        }
    }
}
