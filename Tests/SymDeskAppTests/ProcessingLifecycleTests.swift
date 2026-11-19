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

    /// ACTION-3: the message states the consequence in one sentence.
    private func sentences(_ text: String) -> Int {
        text.split(whereSeparator: { ".!?".contains($0) }).count
    }

    func testTheQuitConfirmationCopy() {
        XCTAssertEqual(LifecyclePolicy.stopProcessingTitle, "Stop processing and quit?")
        XCTAssertTrue(LifecyclePolicy.stopProcessingMessage.contains("stays on this Mac"))
        XCTAssertTrue(LifecyclePolicy.stopProcessingMessage.contains("transcribe it again"))
        XCTAssertEqual(LifecyclePolicy.stopProcessingConfirmButton, "Stop and Quit")
        XCTAssertEqual(sentences(LifecyclePolicy.stopProcessingMessage), 1)
    }

    /// Review M-2: the recording dialog's "Stop and Quit" also stops a running job, so it says so.
    func testTheRecordingQuitMessageNamesARunningTranscriptionAndStaysOneSentence() {
        let recordingOnly = LifecyclePolicy.stopRecordingMessage(processingActive: false)
        let both = LifecyclePolicy.stopRecordingMessage(processingActive: true)
        XCTAssertFalse(recordingOnly.contains("transcription"))
        XCTAssertTrue(recordingOnly.contains("keeps the audio"))
        XCTAssertTrue(both.contains("transcription"), "the second thing Stop and Quit stops")
        XCTAssertTrue(both.contains("stops the recording"))
        XCTAssertTrue(both.contains("keeps all audio"))
        XCTAssertEqual(sentences(recordingOnly), 1)
        XCTAssertEqual(sentences(both), 1)
        XCTAssertNotEqual(recordingOnly, both)
    }

    /// Review M-8: a running job is visible without a window and without the menu bar item.
    func testTheDockBadgeShowsTheJobOnlyWhenTheMenuBarItemIsAbsent() {
        let id = UUID()
        func badge(_ activity: MeetingProcessor.Activity, menuBar: Bool) -> String? {
            ProcessingIndicator.dockBadge(for: activity, menuBarItemPresent: menuBar)
        }
        XCTAssertNil(badge(.idle, menuBar: false), "no job, no badge")
        XCTAssertEqual(badge(.running(id, .preparing, fraction: nil), menuBar: false), "…")
        XCTAssertEqual(badge(.running(id, .transcribing, fraction: 0.42), menuBar: false), "42 %")
        XCTAssertEqual(badge(.running(id, .transcribing, fraction: 0), menuBar: false), "0 %")
        XCTAssertEqual(badge(.running(id, .finishing, fraction: 1), menuBar: false), "100 %")
        XCTAssertEqual(badge(.downloadingModel(id, fraction: 0.4), menuBar: false), "40 %")
        XCTAssertEqual(badge(.downloadingModel(id, fraction: nil), menuBar: false), "…")
        XCTAssertEqual(badge(.stopping(id), menuBar: false), "…")
        for activity: MeetingProcessor.Activity in [
            .running(id, .transcribing, fraction: 0.5), .downloadingModel(id, fraction: nil),
            .stopping(id),
        ] {
            XCTAssertNil(
                badge(activity, menuBar: true), "the menu bar status row already shows the job")
        }
    }
}
