import XCTest

@testable import SymDesk

/// Table tests for the pure lifecycle decisions. No AppKit, no recorder.
final class LifecyclePolicyTests: XCTestCase {
    private struct Row {
        let recordingActive: Bool
        let menuBarEnabled: Bool
        let systemDefault: Bool
        let inserted: Bool
        let terminates: Bool
    }

    func testMenuBarItemAndLastWindowPolicyTable() {
        let table: [Row] = [
            // Nothing needs the app: today's behaviour is unchanged.
            Row(recordingActive: false, menuBarEnabled: false, systemDefault: false, inserted: false, terminates: false),
            Row(recordingActive: false, menuBarEnabled: false, systemDefault: true, inserted: false, terminates: true),
            // The setting alone keeps the app and the item.
            Row(recordingActive: false, menuBarEnabled: true, systemDefault: false, inserted: true, terminates: false),
            Row(recordingActive: false, menuBarEnabled: true, systemDefault: true, inserted: true, terminates: false),
            // A capture keeps the app and shows the item even with the setting off.
            Row(recordingActive: true, menuBarEnabled: false, systemDefault: false, inserted: true, terminates: false),
            Row(recordingActive: true, menuBarEnabled: false, systemDefault: true, inserted: true, terminates: false),
            Row(recordingActive: true, menuBarEnabled: true, systemDefault: false, inserted: true, terminates: false),
            Row(recordingActive: true, menuBarEnabled: true, systemDefault: true, inserted: true, terminates: false),
        ]
        for row in table {
            let label = "recording=\(row.recordingActive) menuBar=\(row.menuBarEnabled) default=\(row.systemDefault)"
            XCTAssertEqual(
                LifecyclePolicy.menuBarItemInserted(
                    recordingActive: row.recordingActive, menuBarEnabled: row.menuBarEnabled),
                row.inserted, label)
            XCTAssertEqual(
                LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                    recordingActive: row.recordingActive, menuBarEnabled: row.menuBarEnabled,
                    systemDefault: row.systemDefault),
                row.terminates, label)
        }
    }

    func testTheKeepRunningRuleFollowsTheMenuBarItemExactly() {
        for recording in [false, true] {
            for menuBar in [false, true] {
                let inserted = LifecyclePolicy.menuBarItemInserted(
                    recordingActive: recording, menuBarEnabled: menuBar)
                // With the system default flipped to "terminate", the app may only
                // stay alive exactly while the menu bar item is present.
                XCTAssertEqual(
                    LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                        recordingActive: recording, menuBarEnabled: menuBar, systemDefault: true),
                    !inserted)
            }
        }
    }

    func testTodaysDefaultIsRecordedAsKeepRunning() {
        XCTAssertFalse(LifecyclePolicy.systemDefaultTerminatesAfterLastWindowClosed)
        XCTAssertFalse(
            LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                recordingActive: false, menuBarEnabled: false))
    }

    func testQuitDecision() {
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: false), .terminateNow)
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: true), .confirmStopAndQuit)
    }
}
