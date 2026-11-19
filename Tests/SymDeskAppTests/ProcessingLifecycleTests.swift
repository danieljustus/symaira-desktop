import XCTest

@testable import SymDesk

/// The quit rule for a running transcription job, next to the recording rule. A job does not
/// keep the menu bar item or the app alive by itself: those inputs are unchanged and
/// `LifecyclePolicyTests` still pins their table.
final class ProcessingLifecycleTests: XCTestCase {
    func testQuitDecisionTableWithProcessing() {
        struct Row {
            let recording: Bool
            let transitioning: Bool
            let processing: Bool
            let decision: LifecyclePolicy.QuitDecision
        }
        let table = [
            Row(recording: false, transitioning: false, processing: false, decision: .terminateNow),
            Row(recording: false, transitioning: false, processing: true, decision: .confirmStopProcessingAndQuit),
            // The recording prompt is the stronger one; Stop and Quit also stops the job.
            Row(recording: true, transitioning: false, processing: false, decision: .confirmStopAndQuit),
            Row(recording: true, transitioning: false, processing: true, decision: .confirmStopAndQuit),
            // A transition in progress waits first, whatever else is running.
            Row(recording: false, transitioning: true, processing: false, decision: .waitForTransition),
            Row(recording: false, transitioning: true, processing: true, decision: .waitForTransition),
        ]
        for row in table {
            XCTAssertEqual(
                LifecyclePolicy.quitDecision(
                    recordingActive: row.recording, transitioning: row.transitioning,
                    processingActive: row.processing),
                row.decision,
                "recording=\(row.recording) transitioning=\(row.transitioning) processing=\(row.processing)")
        }
    }

    func testTheOldTwoArgumentCallStillMeansNoProcessing() {
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: false), .terminateNow)
        XCTAssertEqual(LifecyclePolicy.quitDecision(recordingActive: true), .confirmStopAndQuit)
    }

    func testProcessingDoesNotKeepTheMenuBarItemOrTheAppAlive() {
        // No input for processing exists on either function, so it cannot change them.
        for recording in [false, true] {
            for menuBar in [false, true] {
                for dictation in [false, true] {
                    let inserted = recording || menuBar || dictation
                    XCTAssertEqual(
                        LifecyclePolicy.menuBarItemInserted(
                            recordingActive: recording, menuBarEnabled: menuBar,
                            dictationEnabled: dictation),
                        inserted)
                    XCTAssertEqual(
                        LifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                            recordingActive: recording, menuBarEnabled: menuBar,
                            dictationEnabled: dictation, systemDefault: true),
                        !inserted)
                }
            }
        }
    }

    func testTheQuitConfirmationCopy() {
        XCTAssertEqual(LifecyclePolicy.stopProcessingTitle, "Stop processing and quit?")
        XCTAssertTrue(LifecyclePolicy.stopProcessingMessage.contains("stays on this Mac"))
        XCTAssertTrue(LifecyclePolicy.stopProcessingMessage.contains("transcribe it again"))
        XCTAssertEqual(LifecyclePolicy.stopProcessingConfirmButton, "Stop and Quit")
    }
}
