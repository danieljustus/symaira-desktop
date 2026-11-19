import XCTest

@testable import SymDesk

/// Table tests for the pure lifecycle decisions. No AppKit, no recorder.
final class LifecyclePolicyTests: XCTestCase {
    private struct Row {
        let recordingActive: Bool
        let menuBarEnabled: Bool
        let dictationEnabled: Bool
        let inserted: Bool
    }

    /// recording x menuBarEnabled x dictationEnabled: the item is present when any is on.
    private static let table: [Row] = [
        // Nothing needs the app: today's behaviour is unchanged.
        Row(recordingActive: false, menuBarEnabled: false, dictationEnabled: false, inserted: false),
        // The setting alone, dictation alone, or a capture alone each keep the item.
        Row(recordingActive: false, menuBarEnabled: true, dictationEnabled: false, inserted: true),
        Row(recordingActive: false, menuBarEnabled: false, dictationEnabled: true, inserted: true),
        Row(recordingActive: true, menuBarEnabled: false, dictationEnabled: false, inserted: true),
        // Combinations.
        Row(recordingActive: false, menuBarEnabled: true, dictationEnabled: true, inserted: true),
        Row(recordingActive: true, menuBarEnabled: true, dictationEnabled: false, inserted: true),
        Row(recordingActive: true, menuBarEnabled: false, dictationEnabled: true, inserted: true),
        Row(recordingActive: true, menuBarEnabled: true, dictationEnabled: true, inserted: true),
    ]

    func testMenuBarItemAndLastWindowPolicyTable() {
        XCTAssertEqual(Self.table.count, 8, "the full 2x2x2 table")
        for row in Self.table {
            for systemDefault in [false, true] {
                let label =
                    "recording=\(row.recordingActive) menuBar=\(row.menuBarEnabled) dictation=\(row.dictationEnabled) default=\(systemDefault)"
                XCTAssertEqual(
                    LifecyclePolicy.menuBarItemInserted(
                        recordingActive: row.recordingActive, menuBarEnabled: row.menuBarEnabled,
                        dictationEnabled: row.dictationEnabled),
                    row.inserted, label)
                // Present item: the app stays. Absent: today's default applies.
                XCTAssertEqual(
                    LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                        recordingActive: row.recordingActive, menuBarEnabled: row.menuBarEnabled,
                        dictationEnabled: row.dictationEnabled, systemDefault: systemDefault),
                    row.inserted ? false : systemDefault, label)
            }
        }
    }

    func testDictationAloneKeepsTheAppRunningAfterTheLastWindowCloses() {
        XCTAssertFalse(
            LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                recordingActive: false, menuBarEnabled: false, dictationEnabled: true,
                systemDefault: true))
        XCTAssertTrue(
            LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                recordingActive: false, menuBarEnabled: false, dictationEnabled: false,
                systemDefault: true))
    }

    func testTodaysDefaultIsRecordedAsKeepRunning() {
        XCTAssertFalse(LifecyclePolicy.systemDefaultTerminatesAfterLastWindowClosed)
        XCTAssertFalse(
            LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                recordingActive: false, menuBarEnabled: false, dictationEnabled: false))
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

    func testMenuBarSettingIsClearedOnlyWhenNothingNeedsTheItem() {
        func after(recording: Bool, dictation: Bool, current: Bool) -> Bool {
            LifecyclePolicy.menuBarEnabledAfterRemoval(
                recordingActive: recording, dictationEnabled: dictation, current: current)
        }
        XCTAssertFalse(after(recording: false, dictation: false, current: true))
        XCTAssertTrue(after(recording: true, dictation: false, current: true))
        XCTAssertTrue(after(recording: false, dictation: true, current: true))
        XCTAssertTrue(after(recording: true, dictation: true, current: true))
        XCTAssertFalse(after(recording: true, dictation: false, current: false))
        XCTAssertFalse(after(recording: false, dictation: true, current: false))
    }

    /// Dictation is momentary (audio only while a key is held, nothing saved), so quitting
    /// while it is on asks nothing and waits for nothing. A recording still does.
    func testQuitNeedsNoConfirmationForDictationButStillForARecording() {
        // `quitDecision` takes no dictation input at all: it cannot depend on it.
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: false), .terminateNow)
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: true), .confirmStopAndQuit)
        XCTAssertEqual(
            LifecyclePolicy.quitDecision(recordingActive: false, transitioning: true),
            .waitForTransition)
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
