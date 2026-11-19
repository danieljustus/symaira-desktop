import AppKit
import SwiftUI
import SymairaTheme

/// The recording flow as one panel: permission gate, purpose, consent
/// confirmation, then the live controls. Used by the Meetings screen and by
/// the menu bar content, so both show the same states.
///
/// `onCancelEntry` is set by the Meetings screen, where the panel is revealed by
/// "Record Meeting" and can be put away again. The menu bar passes `nil`.
struct RecordingPanel: View {
    @ObservedObject var recorder: MeetingRecorder
    var onCancelEntry: (() -> Void)?

    @State private var purpose = ""

    var body: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await recorder.checkPermissions() }
        .onReceive(
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
        ) { _ in
            Task { await recorder.checkPermissions() }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch recorder.state {
        case .permissionRequired:
            RecordingPermissionView(recorder: recorder)
            cancelEntryButton
        case .idle:
            purposeEntry
        case .consentConfirmation:
            consentStep
        case .starting:
            workingRow("Starting capture…")
        case .recording(let elapsed):
            activeSection(elapsed: elapsed, paused: false)
        case .paused(let elapsed):
            activeSection(elapsed: elapsed, paused: true)
        case .stopping:
            workingRow("Saving recording…")
        case .failed(let message):
            SymairaNotice(
                title: "Recording Failed",
                message: message + " Start again when you are ready.",
                tone: .critical
            )
            Button("Dismiss") { recorder.resetToIdle() }
                .symairaButtonStyle(.secondary)
        case .completed(let meetingID):
            SymairaNotice(
                title: "Recording Saved",
                message:
                    "The meeting is in the local Meet store. It appears under Import Existing SymMeet Meeting.",
                tone: .positive
            )
            HStack(spacing: SymairaSpacing.small) {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.selectFile(
                        nil,
                        inFileViewerRootedAtPath: recorder.meetingDirectory(for: meetingID).path)
                }
                .symairaButtonStyle(.secondary)
                Button("Dismiss") {
                    recorder.resetToIdle()
                    onCancelEntry?()
                }
                .symairaButtonStyle(.secondary)
            }
        }
    }

    // MARK: Steps

    private var trimmedPurpose: String {
        purpose.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var purposeEntry: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            Text("New Recording")
                .symairaText(.subheading)
            Text("Purpose")
                .symairaText(.caption)
            TextField("Weekly sync with the design team", text: $purpose)
                .textFieldStyle(.symaira)
                .accessibilityLabel("Purpose of the recording")
            Text(
                trimmedPurpose.isEmpty
                    ? "Required. It becomes the scope of your consent for this recording."
                    : "Audio is captured and processed locally on this device."
            )
            .symairaText(.caption)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: SymairaSpacing.small) {
                Button {
                    let value = trimmedPurpose
                    Task { await recorder.initiateRecording(purpose: value) }
                } label: {
                    Label("Review Consent", symairaIcon: .record)
                }
                .symairaButtonStyle(.primary)
                .disabled(trimmedPurpose.isEmpty)
                cancelEntryButton
            }
        }
    }

    private var consentStep: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            Text("Confirm Consent")
                .symairaText(.subheading)
            Text(
                "By confirming, you attest that all participants have been informed and you authorize this recording. Audio is captured and processed locally on this device."
            )
            .symairaText(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: SymairaSpacing.small) {
                Button {
                    Task { await recorder.confirmConsent(attested: true) }
                } label: {
                    Label("Confirm and Start Recording", symairaIcon: .record)
                }
                .symairaButtonStyle(.primary)
                Button("Cancel") { recorder.cancelConsent() }
                    .symairaButtonStyle(.secondary)
            }
        }
    }

    private func activeSection(elapsed: TimeInterval, paused: Bool) -> some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            HStack(spacing: SymairaSpacing.small) {
                Circle()
                    .fill(paused ? SymairaTokens.warning : SymairaTokens.critical)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(paused ? "Paused" : "Recording")
                    .symairaText(.subheading)
                Spacer(minLength: SymairaSpacing.small)
                Text(MeetingRecorder.formatElapsed(elapsed))
                    .symairaText(.mono)
                    .monospacedDigit()
                    .accessibilityLabel("Elapsed \(MeetingRecorder.formatElapsed(elapsed))")
            }
            .accessibilityElement(children: .combine)

            HStack(spacing: SymairaSpacing.small) {
                Button {
                    Task { await recorder.stop() }
                } label: {
                    Label("Stop and Save", symairaIcon: .stop)
                }
                .symairaButtonStyle(.primary)
                if paused {
                    Button {
                        Task { await recorder.resume() }
                    } label: {
                        Label("Resume", symairaIcon: .play)
                    }
                    .symairaButtonStyle(.secondary)
                } else {
                    Button {
                        Task { await recorder.pause() }
                    } label: {
                        Label("Pause", symairaIcon: .pause)
                    }
                    .symairaButtonStyle(.secondary)
                }
            }
        }
    }

    private func workingRow(_ text: String) -> some View {
        HStack(spacing: SymairaSpacing.small) {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(text)
            Text(text)
                .symairaText(.secondary)
        }
    }

    @ViewBuilder
    private var cancelEntryButton: some View {
        if let onCancelEntry {
            Button("Cancel") { onCancelEntry() }
                .symairaButtonStyle(.secondary)
        }
    }
}
