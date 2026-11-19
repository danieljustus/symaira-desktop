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

    /// Quit decision table (review I2): a transition in progress is never
    /// answered with an immediate terminate.
    func testQuitDecisionTableCoversTransitionalStates() {
        struct Row {
            let active: Bool
            let transitioning: Bool
            let decision: LifecyclePolicy.QuitDecision
        }
        let table = [
            Row(active: false, transitioning: false, decision: .terminateNow),
            Row(active: true, transitioning: false, decision: .confirmStopAndQuit),
            // Starting or stopping: wait for it to settle, then decide again.
            Row(active: false, transitioning: true, decision: .waitForTransition),
            // Not reachable from the recorder (the states are exclusive); the
            // wait still wins so a half-finished save is never cut off.
            Row(active: true, transitioning: true, decision: .waitForTransition),
        ]
        for row in table {
            XCTAssertEqual(
                LifecyclePolicy.quitDecision(
                    recordingActive: row.active, transitioning: row.transitioning),
                row.decision, "active=\(row.active) transitioning=\(row.transitioning)")
        }
    }

    func testTerminationTimeoutsAreBounded() {
        XCTAssertGreaterThan(LifecyclePolicy.terminationTimeout, 0)
        XCTAssertLessThanOrEqual(LifecyclePolicy.terminationTimeout, 60)
    }

    func testMenuBarSettingIsClearedOnlyWhenNoCaptureIsActive() {
        XCTAssertFalse(LifecyclePolicy.menuBarEnabledAfterRemoval(recordingActive: false, current: true))
        XCTAssertTrue(LifecyclePolicy.menuBarEnabledAfterRemoval(recordingActive: true, current: true))
        XCTAssertFalse(LifecyclePolicy.menuBarEnabledAfterRemoval(recordingActive: true, current: false))
    }

    @MainActor
    func testBoundedWaitReportsAFinishedOperation() async {
        let finished = await BoundedWait.run(timeout: 5) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(finished)
    }

    @MainActor
    func testBoundedWaitGivesUpOnAnOperationThatNeverReturns() async {
        let started = Date()
        let finished = await BoundedWait.run(timeout: 0.15) {
            try? await Task.sleep(for: .seconds(30))
        }
        XCTAssertFalse(finished)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}
