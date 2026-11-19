import SwiftUI
import SymDeskCore
import SymairaTheme

/// Meeting library: imported meeting notes plus SymMeet meetings still
/// available to import, and the in-app recording flow. Selecting an imported
/// meeting loads it in `MeetingReviewView` on the right.
struct MeetingsView: View {
    @EnvironmentObject var core: DeskCore
    @EnvironmentObject var recorder: MeetingRecorder
    @StateObject private var model: MeetingReviewModel
    /// Set by "Record Meeting"; reveals the recording panel until the user
    /// cancels or the flow is dismissed.
    @State private var showsRecordingEntry = false

    init(dataSource: MeetingsDataSource? = nil) {
        // `dataSource` is only ever overridden by tests/previews; production
        // call sites resolve `DeskCore.shared` here rather than threading it
        // through `ContentView`, matching how every other workspace view in
        // this app reaches the core via `@EnvironmentObject`.
        _model = StateObject(wrappedValue: MeetingReviewModel(dataSource: dataSource ?? DeskCore.shared))
    }

    var body: some View {
        HStack(spacing: 0) {
            libraryLane
                .frame(minWidth: 320, maxWidth: 420)

            Divider()

            if model.selectedPath != nil {
                MeetingReviewView(model: model)
            } else {
                noSelectionState
            }
        }
        .task { await model.loadLibrary() }
        .onChange(of: recorder.state) { _, state in
            // A finished recording is in the Meet store: refresh the library so
            // `meeting available` lists it. Transcription and import attach to
            // `MeetingRecorder.onRecordingStored` in a later package.
            if case .completed = state { Task { await model.loadLibrary() } }
        }
    }

    private var showsRecordingPanel: Bool {
        showsRecordingEntry || recorder.isFlowInProgress
    }

    private var libraryLane: some View {
        VStack(spacing: 0) {
            header
            if showsRecordingPanel {
                RecordingPanel(recorder: recorder, onCancelEntry: { showsRecordingEntry = false })
                    .padding(.horizontal, SymairaSpacing.large)
                    .padding(.bottom, SymairaSpacing.large)
            }
            Divider()

            if isLibraryEmpty {
                SymairaEmptyState(
                    icon: .microphone,
                    title: "No Meetings Yet",
                    message: "Press Record Meeting to capture one, or import a recording that the Meet store already holds."
                )
            } else {
                libraryList
            }

            if let importError = model.importError {
                Text(importError)
                    .symairaText(.caption, respectsForeground: false)
                    .foregroundStyle(SymairaTokens.critical)
                    .padding(8)
            }
        }
        .overlay {
            if case .loading = model.libraryState, model.importedMeetings.isEmpty {
                SymairaLoadingState("Loading meetings…")
            }
        }
    }

    private var libraryList: some View {
        List {
            if !model.libraryFailures.isEmpty {
                Section("Needs Attention") {
                    ForEach(model.libraryFailures) { failure in
                        libraryFailureRow(failure)
                    }
                }
            }

            if !model.importedMeetings.isEmpty {
                Section("Meetings") {
                    ForEach(model.importedMeetings) { meeting in
                        meetingRow(meeting)
                    }
                }
            }

            Section("Import Existing SymMeet Meeting") {
                if let error = model.availableMeetingsError {
                    Text(error)
                        .symairaText(.caption)
                } else if model.availableMeetings.isEmpty {
                    Text("No new meetings to import.")
                        .symairaText(.caption)
                } else {
                    ForEach(model.availableMeetings) { meeting in
                        availableRow(meeting)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .listStyle(.sidebar)
    }

    /// Loaded, nothing to show and nothing failed: the list is genuinely empty.
    private var isLibraryEmpty: Bool {
        var loaded = false
        if case .loaded = model.libraryState { loaded = true }
        return Self.libraryIsEmpty(
            loaded: loaded,
            importedCount: model.importedMeetings.count,
            failureCount: model.libraryFailures.count,
            availableCount: model.availableMeetings.count,
            hasAvailableError: model.availableMeetingsError != nil,
            panelVisible: showsRecordingPanel)
    }

    /// Pure so the empty state is unit-testable: it shows only after a
    /// successful load with nothing to list, no failed file, no import error
    /// and no open recording panel. A failed load never reads as empty (STATE-8).
    nonisolated static func libraryIsEmpty(
        loaded: Bool, importedCount: Int, failureCount: Int, availableCount: Int,
        hasAvailableError: Bool, panelVisible: Bool
    ) -> Bool {
        loaded && importedCount == 0 && failureCount == 0 && availableCount == 0
            && !hasAvailableError && !panelVisible
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Meetings")
                    .symairaText(.title)
                if case .failed(let message) = model.libraryState {
                    Text(message)
                        .symairaText(.caption, respectsForeground: false)
                        .foregroundStyle(SymairaTokens.critical)
                }
            }
            Spacer()
            recordingButton
            Button(action: { Task { await model.loadLibrary() } }) {
                SymairaIconView(.refresh, size: 16)
            }
            .symairaButtonStyle(.secondary)
            .accessibilityLabel("Refresh meeting library")
        }
        .padding(16)
    }

    /// Starts the in-app recording flow: permission gate, purpose, consent
    /// confirmation, then recording. The button only reveals the panel; capture
    /// starts when the user confirms consent there. It is hidden while the panel
    /// is open so the screen keeps one primary action.
    @ViewBuilder
    private var recordingButton: some View {
        if !showsRecordingPanel {
            Button(action: { showsRecordingEntry = true }) {
                Label("Record Meeting", symairaIcon: .record)
            }
            .symairaButtonStyle(.primary)
            .accessibilityHint("Opens the recording steps. Recording starts only after you confirm consent.")
        }
    }

    private func libraryFailureRow(_ failure: MeetingListFailure) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Could not read \(fileName(for: failure.path))", symairaIcon: .warning)
                .symairaText(.caption, respectsForeground: false)
                .foregroundStyle(SymairaTokens.critical)
            Text(failure.path)
                .symairaText(.monoSmall)
                .lineLimit(2)
            Text(failure.message)
                .symairaText(.caption)
                .lineLimit(3)
            HStack(spacing: 8) {
                if canRevealFiles {
                    Button("Reveal") { reveal(path: failure.path) }
                        .symairaButtonStyle(.secondary)
                }
                Button("Skip") { model.skipLibraryFailure(path: failure.path) }
                    .symairaButtonStyle(.secondary)
            }
        }
        .padding(8)
        .background(SymairaTokens.criticalSoft)
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .stroke(SymairaTokens.critical.opacity(0.35), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Meeting file could not be read: \(failure.path)")
    }

    private var canRevealFiles: Bool {
        !core.isRemote && core.vaultPath != nil
    }

    private func fileName(for path: String) -> String {
        URL(fileURLWithPath: path).lastPathComponent
    }

    private func reveal(path: String) {
        guard let vaultPath = core.vaultPath else { return }
        let fileURL = URL(fileURLWithPath: vaultPath).appendingPathComponent(path)
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    private func meetingRow(_ meeting: MeetingNoteSummary) -> some View {
        Button(action: { Task { await model.selectMeeting(path: meeting.path) } }) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(meeting.title.isEmpty ? meeting.meetingID : meeting.title)
                        .symairaText(.callout)
                        .lineLimit(1)
                    Spacer()
                    reviewBadge(meeting.reviewState)
                }
                Text(meeting.startedAt)
                    .symairaText(.caption)
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(model.selectedPath == meeting.path ? SymairaTokens.selection : Color.clear)
        .cornerRadius(6)
    }

    private func availableRow(_ meeting: AvailableMeeting) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(meeting.meetingID)
                    .symairaText(.callout)
                Text(meeting.source)
                    .symairaText(.caption)
            }
            Spacer()
            if model.isImporting {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Loading meetings…")
            } else {
                Button("Import") {
                    Task { await model.importMeeting(meetingID: meeting.meetingID) }
                }
                .symairaButtonStyle(.secondary)
            }
        }
    }

    private func reviewBadge(_ state: String) -> some View {
        let label = state.isEmpty ? "unreviewed" : state
        return SymairaBadge(label, tone: label == "reviewed" ? .positive : .warning)
    }

    private var noSelectionState: some View {
        SymairaEmptyState(
            icon: .team,
            title: "No Meeting Selected",
            message: "Select a meeting to review its transcript and speakers."
        )
    }
}
