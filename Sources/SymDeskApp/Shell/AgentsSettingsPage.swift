import SwiftUI
import SymairaTheme

/// Settings ▸ Agents: when the Agents area shows itself and how the app finds
/// `symbrain`. Switches apply at once; Apply Path and Check Again are
/// secondary actions (no primary action on this page, NN-4).
struct AgentsSettingsPage: View {
    @ObservedObject private var connection = BrainConnection.shared
    @ObservedObject private var status = BrainConnection.shared.status
    @ObservedObject private var probe = BrainConnection.shared.probe
    @AppStorage(AgentsPreferenceKey.areaMode) private var mode: AgentsAreaMode = .automatic
    @State private var pathDraft = ""
    @FocusState private var pathFocused: Bool

    private var pagesAvailable: Bool { AgentsAreaGate.pagesAvailable() }
    private var applied: String { connection.binaryPathOverride }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
                visibility
                connectionSection
            }
            .padding(SymairaSpacing.xLarge)
            .frame(maxWidth: SymairaMetrics.readableContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(SymairaTokens.canvas)
        .onAppear { pathDraft = applied }
        .task(id: connection.generation) { await connection.refreshStatus() }
    }

    // MARK: - Visibility

    @ViewBuilder
    private var visibility: some View {
        if pagesAvailable {
            SymairaFormSection(
                "Visibility",
                footer: "Agents appear automatically when a supported harness is found on this Mac."
            ) {
                SymairaFormRow("Show Agents Area", description: "Choose when the Agents area appears in the sidebar.") {
                    SymairaSegmentedControl(
                        "Show Agents Area", selection: $mode,
                        options: AgentsAreaMode.allCases.map { (value: $0, label: $0.title) }
                    )
                    .frame(width: 300)
                }
                SymairaFormDivider()
                SymairaFormRow("Harness Check", description: probeSummary) {
                    Button("Check Again") { connection.refreshDetection() }
                        .symairaButtonStyle(.secondary)
                        .disabled(probe.isChecking)
                }
            }
        } else {
            SymairaNotice(
                message: "The Agents area arrives in a later version of Symaira Desktop. "
                    + "You can already tell the app where symbrain is installed.",
                tone: .informative)
        }
    }

    private var probeSummary: String {
        if probe.isChecking { return "Checking…" }
        switch probe.outcome {
        case .detected(let names): return "Detected: " + names.joined(separator: ", ")
        case .noHarness: return "No harness found"
        case .binaryMissing: return "No harness found: symbrain is not installed."
        case .failed(let message): return "Could not check: \(message)"
        case nil: return probe.detected ? "A harness was found on the last check." : "Not checked yet."
        }
    }

    // MARK: - Connection

    private var connectionSection: some View {
        SymairaFormSection(
            "Connection",
            footer: "Leave the path empty to find symbrain in the app, on PATH and in the Homebrew prefixes."
        ) {
            if status.state == .missing {
                SymairaNotice(message: BrainConnection.installHint, tone: .informative)
                    .padding(.bottom, SymairaSpacing.small)
            }
            SymairaFormRow("CLI Status") {
                SymairaStatusLabel(status.label, tone: status.tone)
            }
            SymairaFormDivider()
            SymairaFormRow("CLI Path") {
                TextField("Auto-detect", text: $pathDraft)
                    .textFieldStyle(.symaira(isFocused: pathFocused))
                    .focused($pathFocused)
                    .frame(width: 280)
                    .onSubmit(applyPath)
            }
            HStack(spacing: SymairaSpacing.medium) {
                Spacer()
                Button("Use Auto-Detect") {
                    pathDraft = ""
                    applyPath()
                }
                .symairaButtonStyle(.secondary)
                .disabled(applied.isEmpty && pathDraft.isEmpty)
                Button("Apply Path", action: applyPath)
                    .symairaButtonStyle(.secondary)
                    .disabled(pathDraft.trimmingCharacters(in: .whitespaces) == applied)
            }
            .padding(.bottom, SymairaSpacing.small)
        }
    }

    /// Writing per keystroke would rebuild the client on every character.
    private func applyPath() {
        connection.apply(binaryPath: pathDraft)
    }
}
