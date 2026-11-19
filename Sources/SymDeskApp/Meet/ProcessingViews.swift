import SwiftUI
import SymairaTheme

// Views for the transcription job (screen card: docs/meet-recording-screens.md, "Meetings:
// transcription"). The row model is a pure function of the processor's state so every state can
// be tested without a view.

/// What one row of "Recordings" shows and offers.
struct PendingRecordingRowModel: Equatable {
    enum Action: Equatable {
        case transcribe
        case cancel
        case tryAgain
        case none
    }

    var caption: String
    /// Determinate progress, `0...1`. `nil` with `showsProgress` is an indeterminate spinner.
    var fraction: Double?
    var showsProgress: Bool
    var action: Action
    var actionEnabled: Bool
    var errorTitle: String?
    var errorMessage: String?

    static func make(
        recording: PendingRecording,
        activity: MeetingProcessor.Activity,
        failure: String?,
        modelInstalled: Bool?,
        modelDownloadBytes: Int64?
    ) -> PendingRecordingRowModel {
        let busyElsewhere = activity.meetingID != nil && activity.meetingID != recording.id

        if activity.meetingID == recording.id {
            switch activity {
            case .idle:
                break
            case .downloadingModel(_, let fraction):
                return PendingRecordingRowModel(
                    caption: ProcessingCaption.text(for: activity) ?? "",
                    fraction: fraction, showsProgress: true, action: .cancel,
                    actionEnabled: true)
            case .running(_, _, let fraction):
                return PendingRecordingRowModel(
                    caption: ProcessingCaption.text(for: activity) ?? "",
                    fraction: fraction, showsProgress: true, action: .cancel,
                    actionEnabled: true)
            case .stopping:
                return PendingRecordingRowModel(
                    caption: "Stopping…", fraction: nil, showsProgress: true, action: .none,
                    actionEnabled: false)
            }
        }

        if let failure {
            return PendingRecordingRowModel(
                caption: "The recording is still on this Mac.", fraction: nil, showsProgress: false,
                action: .tryAgain, actionEnabled: !busyElsewhere, errorTitle: "Transcription Failed",
                errorMessage: failure)
        }

        if busyElsewhere {
            return PendingRecordingRowModel(
                caption: "Another recording is being transcribed.", fraction: nil,
                showsProgress: false, action: .transcribe, actionEnabled: false)
        }

        let caption =
            modelInstalled == false
            ? "Needs the speech model\(sizeText(modelDownloadBytes)). It is downloaded when you press Transcribe."
            : "Not transcribed yet."
        return PendingRecordingRowModel(
            caption: caption, fraction: nil, showsProgress: false, action: .transcribe,
            actionEnabled: true)
    }

    /// The VoiceOver label of the row's button. Every row has the same visible verb, so the
    /// label names the recording by its date and time, the same text as the row's title.
    static func actionAccessibilityLabel(for action: Action, recordedAt: Date) -> String? {
        let when = recordedAt.formatted(date: .abbreviated, time: .shortened)
        switch action {
        case .transcribe: return "Transcribe recording from \(when)"
        case .tryAgain: return "Try again to transcribe recording from \(when)"
        case .cancel: return "Cancel transcription of recording from \(when)"
        case .none: return nil
        }
    }

    /// " (about 75 MB)", or nothing when the size is unknown.
    private static func sizeText(_ bytes: Int64?) -> String {
        guard let bytes, bytes > 0 else { return "" }
        let megabytes = Int((Double(bytes) / 1_000_000).rounded())
        return " (about \(megabytes) MB)"
    }
}

/// The one-line description of what the job is doing, shared by the row and the menu bar item.
enum ProcessingCaption {
    static func text(for activity: MeetingProcessor.Activity) -> String? {
        switch activity {
        case .idle:
            return nil
        case .downloadingModel(_, let fraction):
            return "Downloading the speech model…" + percent(fraction)
        case .running(_, let phase, let fraction):
            let base =
                switch phase {
                case .preparing: "Preparing…"
                case .transcribing: "Transcribing…"
                case .finishing: "Saving…"
                }
            return base + percent(fraction)
        case .stopping:
            return "Stopping…"
        }
    }

    private static func percent(_ fraction: Double?) -> String {
        guard let fraction else { return "" }
        return " \(Int((fraction * 100).rounded())) %"
    }
}

/// Where a running job is visible (review M-8). The job never keeps the menu bar item or a
/// window alive, so a recording that ends with the menu bar item off and no window open would
/// otherwise start a job nobody can see. The rule, from GUIDELINES STATE-7/ACTION-7 (progress
/// where the result appears) and A11Y-2 (status as text, not only motion):
///
/// - the **Recordings row** in Meetings always shows the job (this is where the result appears);
/// - the **menu bar item** shows the status row and Cancel while that item exists;
/// - when the item does not exist, the **Dock icon carries a badge** (the percent, or "…"
///   while the progress is unknown) for as long as the job runs. No window is opened, no
///   notification is posted, and nothing takes focus.
enum ProcessingIndicator {
    static func dockBadge(
        for activity: MeetingProcessor.Activity, menuBarItemPresent: Bool
    ) -> String? {
        guard !menuBarItemPresent else { return nil }
        switch activity {
        case .idle:
            return nil
        case .downloadingModel(_, let fraction), .running(_, _, let fraction):
            guard let fraction else { return "…" }
            return "\(Int((min(1, max(0, fraction)) * 100).rounded())) %"
        case .stopping:
            return "…"
        }
    }
}

/// One recording that has no transcript yet, in the Meetings list.
struct PendingRecordingRow: View {
    let recording: PendingRecording
    @ObservedObject var processor: MeetingProcessor

    private var model: PendingRecordingRowModel {
        PendingRecordingRowModel.make(
            recording: recording, activity: processor.activity,
            failure: processor.failures[recording.id], modelInstalled: processor.modelInstalled,
            modelDownloadBytes: processor.modelDownloadBytes)
    }

    var body: some View {
        let model = model
        VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            Text("Recording, \(recording.recordedAt.formatted(date: .abbreviated, time: .shortened))")
                .symairaText(.callout)
                .lineLimit(1)
            if let message = model.errorMessage {
                SymairaNotice(title: model.errorTitle, message: message, tone: .critical)
            }
            Text(model.caption)
                .symairaText(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if model.showsProgress {
                ProcessingProgress(fraction: model.fraction, label: model.caption)
            }
            actionButton(model)
        }
        .padding(.vertical, SymairaSpacing.small)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func actionButton(_ model: PendingRecordingRowModel) -> some View {
        switch model.action {
        case .transcribe, .tryAgain:
            Button(model.action == .tryAgain ? "Try Again" : "Transcribe") {
                processor.beginTranscription(recording.id)
            }
            .symairaButtonStyle(.secondary)
            .disabled(!model.actionEnabled)
            .accessibilityLabel(
                PendingRecordingRowModel.actionAccessibilityLabel(
                    for: model.action, recordedAt: recording.recordedAt) ?? "")
        case .cancel:
            Button("Cancel") { processor.cancelProcessing() }
                .symairaButtonStyle(.secondary)
                .accessibilityLabel(
                    PendingRecordingRowModel.actionAccessibilityLabel(
                        for: model.action, recordedAt: recording.recordedAt) ?? "")
        case .none:
            EmptyView()
        }
    }
}

/// A bar when the fraction is known, a small spinner when it is not. The words are the caption
/// next to it.
struct ProcessingProgress: View {
    let fraction: Double?
    let label: String

    var body: some View {
        if let fraction {
            ProgressView(value: min(1, max(0, fraction)))
                .progressViewStyle(SymairaProgressStyle())
                .accessibilityLabel(label)
                .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
        } else {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(label)
        }
    }
}

/// The job's status at the top of the menu bar item, while there is a job.
struct ProcessingStatusRow: View {
    @ObservedObject var processor: MeetingProcessor

    var body: some View {
        if let caption = ProcessingCaption.text(for: processor.activity) {
            VStack(alignment: .leading, spacing: SymairaSpacing.small) {
                Text("Transcription")
                    .symairaText(.subheading)
                Text(caption)
                    .symairaText(.caption)
                ProcessingProgress(fraction: fraction, label: caption)
                if case .stopping = processor.activity {
                    EmptyView()
                } else {
                    Button("Cancel") { processor.cancelProcessing() }
                        .symairaButtonStyle(.secondary)
                        .accessibilityLabel("Cancel transcription")
                }
            }
        }
    }

    private var fraction: Double? {
        switch processor.activity {
        case .downloadingModel(_, let value), .running(_, _, let value): value
        default: nil
        }
    }
}
