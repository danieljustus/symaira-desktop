import SwiftUI
import SymairaTheme

/// Settings ▸ Agents: when the Agents area shows itself and how the app finds
/// `symbrain`. Switches apply at once; Apply Path and Check Again are
/// secondary actions (no primary action on this page, NN-4). The tab exists
/// only while the Agents area is visible (`DeskSettingsHost`), so without the
/// area Settings never runs `symbrain`.
struct AgentsSettingsPage: View {
    @ObservedObject private var connection = BrainConnection.shared
    @ObservedObject private var status = BrainConnection.shared.status
    @ObservedObject private var probe = BrainConnection.shared.probe
    @AppStorage(AgentsPreferenceKey.areaMode) private var mode: AgentsAreaMode = .automatic
    @State private var pathDraft = ""
    @FocusState private var pathFocused: Bool

    private var applied: String { connection.binaryPathOverride }
    private var draftIsApplied: Bool {
        pathDraft.trimmingCharacters(in: .whitespacesAndNewlines) == applied
    }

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

    private var visibility: some View {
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
                // While a check runs the row's caption says "Checking…" (STATE-6).
                Button("Check Again") { connection.refreshDetection() }
                    .symairaButtonStyle(.secondary)
                    .disabled(probe.isChecking)
            }
        }
    }

    /// A version or schema difference never blocks the pages; it is explained here.
    private var compatibilityNotice: String? {
        guard let info = status.versionInfo else { return nil }
        return BrainCompatibility.notice(
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            brainVersion: info.version, brainSchemaVersion: info.schemaVersion)
    }

    private var probeSummary: String {
        if probe.isChecking { return "Checking…" }
        switch probe.outcome {
        case .detected(let names): return "Detected: " + names.joined(separator: ", ")
        case .noHarness: return "No harness found"
        case .binaryMissing: return "No harness found: Symaira is not installed."
        case .failed(let message): return "Could not check: \(message)"
        case nil: return probe.detected ? "A harness was found on the last check." : "Not checked yet."
        }
    }

    // MARK: - Connection

    private var connectionSection: some View {
        SymairaFormSection(
            "Connection",
            footer: "Leave the path empty to find Symaira in the app, on PATH and in the install folders. "
                + "A path you enter is used as is: an absolute path to the Symaira CLI file, or one starting with ~/."
        ) {
            if status.state == .missing {
                SymairaNotice(message: BrainConnection.installHint, tone: .informative)
                    .padding(.bottom, SymairaSpacing.small)
            }
            if let guidance = status.guidance {
                SymairaNotice(message: guidance, tone: .critical)
                    .padding(.bottom, SymairaSpacing.small)
            }
            if let notice = compatibilityNotice {
                SymairaNotice(message: notice, tone: .informative)
                    .padding(.bottom, SymairaSpacing.small)
            }
            SymairaFormRow("CLI Status") {
                SymairaStatusLabel(status.label, tone: status.tone)
            }
            if let info = status.versionInfo {
                SymairaFormDivider()
                SymairaFormRow("Version", description: "From symaira agents version --json.") {
                    Text(verbatim: info.version).symairaText(.body).textSelection(.enabled)
                }
                SymairaFormDivider()
                SymairaFormRow("JSON Schema", description: "The app reads schema \(BrainCompatibility.expectedSchemaVersion).") {
                    Text(verbatim: "\(info.schemaVersion)").symairaText(.body).textSelection(.enabled)
                }
            }
            if let path = connection.resolvedBinaryPath {
                SymairaFormDivider()
                SymairaFormRow("Using", description: "The Symaira CLI file that runs.") {
                    Text(path)
                        .symairaText(.caption)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .frame(maxWidth: 280, alignment: .trailing)
                        .accessibilityLabel("Symaira CLI in use: \(path)")
                }
            }
            SymairaFormDivider()
            SymairaFormRow("CLI Path") {
                TextField("Auto-detect", text: $pathDraft)
                    .textFieldStyle(.symaira(isFocused: pathFocused))
                    .focused($pathFocused)
                    .frame(width: 280)
                    .accessibilityLabel("CLI Path")
                    .onSubmit(applyPath)
            }
            HStack(spacing: SymairaSpacing.medium) {
                if let reason = Self.disabledReason(
                    applied: applied, draft: pathDraft, overrideState: connection.overrideState)
                {
                    Text(reason).symairaText(.caption)
                }
                Spacer()
                Button("Use Auto-Detect") {
                    pathDraft = ""
                    applyPath()
                }
                .symairaButtonStyle(.secondary)
                .disabled(applied.isEmpty && pathDraft.isEmpty)
                Button("Apply Path", action: applyPath)
                    .symairaButtonStyle(.secondary)
                    .disabled(draftIsApplied)
            }
            .padding(.bottom, SymairaSpacing.small)
        }
    }

    /// Why Apply Path is disabled, when that is not obvious (STATE-6). An
    /// empty field with nothing applied needs no sentence, and a path that
    /// is applied but unusable must not read as "already applied".
    static func disabledReason(applied: String, draft: String, overrideState: BrainBinaryOverride) -> String? {
        let current = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard current == applied, !applied.isEmpty else { return nil }
        if overrideState.reason != nil {
            return "This path is applied but not usable. Edit it or use Auto-Detect."
        }
        return "This path is already applied. Edit it to apply another."
    }

    /// Writing per keystroke would rebuild the client on every character.
    private func applyPath() {
        connection.apply(binaryPath: pathDraft)
    }
}

/// The Settings window: `DeskSettingsView` with the Agents tab shown together
/// with the Agents area. It is the one place that connects the two, so the
/// settings views themselves know nothing of the area state.
struct DeskSettingsHost: View {
    @ObservedObject private var agents = AgentsAreaState.shared

    var body: some View {
        DeskSettingsView(agentsTabVisible: agents.showsSettingsTab, symbrainLocation: { BrainAboutLocation.live() })
    }
}
