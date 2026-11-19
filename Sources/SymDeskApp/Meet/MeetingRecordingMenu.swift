import SwiftUI
import SymairaTheme

/// Content of the menu bar item: the transcription status while a job exists, the same
/// recording panel as the Meetings screen, the dictation status and switch, and a way back to
/// the main window.
/// Ported from the Meet agent's `RecordingMenu`; the update banner, version
/// footer and "Quit Agent" are gone (the app has its own updater and a normal
/// Quit).
struct MeetingRecordingMenu: View {
    @ObservedObject var recorder: MeetingRecorder
    @ObservedObject var processor: MeetingProcessor
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            if processor.isBusy {
                ProcessingStatusRow(processor: processor)
                Divider()
            }
            RecordingPanel(recorder: recorder)
            Divider()
            DictationMenuSection()
            Divider()
            Button("Open Symaira Desktop") {
                RecordingHost.shared.revealMainWindow {
                    openWindow(id: DeskWindowID.main)
                }
            }
            .symairaButtonStyle(.secondary)
        }
        .padding(SymairaSpacing.medium)
        .frame(width: 320)
    }
}

/// Label of the menu bar item: a microphone while idle, a record mark with the
/// elapsed time while a capture runs, a pause mark while paused.
struct MeetingMenuBarLabel: View {
    @ObservedObject var recorder: MeetingRecorder

    var body: some View {
        HStack(spacing: 4) {
            Image(symairaIcon: icon, size: 16)
            if case .recording(let elapsed) = recorder.state {
                Text(MeetingRecorder.formatElapsed(elapsed))
                    .monospacedDigit()
            }
        }
        .accessibilityLabel(accessibilityText)
    }

    private var icon: SymairaIcon {
        switch recorder.state {
        case .recording: .record
        case .paused: .pause
        default: .microphone
        }
    }

    private var accessibilityText: String {
        switch recorder.state {
        case .recording(let elapsed): "Recording, \(MeetingRecorder.formatElapsed(elapsed))"
        case .paused(let elapsed): "Recording paused, \(MeetingRecorder.formatElapsed(elapsed))"
        default: "Recording controls"
        }
    }
}
