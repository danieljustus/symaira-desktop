import SwiftUI
import SymairaTheme
import SymDeskCore

/// Preference keys owned by the app shell.
enum DeskPreferenceKey {
    /// Added with the CoreKit workspace; the app was dark-only before.
    static let appearance = "symdesk.appearance"
    /// `DeskSettingsTab` the Settings window opens on; in-app links write it before opening Settings.
    static let selectedSettingsTab = "settings.selectedTab"
}

/// Content of the native Settings window (GUIDELINES SHELL-7). The tab is
/// persisted so in-app links ("Rules", "Search Index", "Companion Tools")
/// can open the window on the right page.
struct DeskSettingsView: View {
    @AppStorage(DeskPreferenceKey.selectedSettingsTab) private var selectedTab: DeskSettingsTab = .general
    /// The Agents tab appears together with the Agents area (`DeskSettingsHost`).
    var agentsTabVisible = false
    /// Where `symbrain` is, for the About block. The host (the Agents side)
    /// supplies it; this view knows nothing of the Agents connection.
    var symbrainLocation: @MainActor () -> ToolLocation = { .notChecked("Not checked.") }

    private var tabs: [DeskSettingsTab] {
        DeskSettingsTab.available(agentsAvailable: agentsTabVisible)
    }

    var body: some View {
        let tabs = tabs
        TabView(selection: Binding(get: { selectedTab.resolved(in: tabs) }, set: { selectedTab = $0 })) {
            ForEach(tabs) { tab in
                page(for: tab)
                    .tabItem {
                        Label { Text(tab.title) } icon: { settingsTabIcon(tab.icon) }
                    }
                    .tag(tab)
            }
        }
        .frame(minWidth: 720, idealWidth: 820, minHeight: 560, idealHeight: 680)
    }

    @ViewBuilder
    private func page(for tab: DeskSettingsTab) -> some View {
        switch tab {
        case .general: GeneralSettingsPage(symbrainLocation: symbrainLocation)
        case .agents: AgentsSettingsPage()
        case .rules: RulesSettingsView()
        case .searchIndex: RetrievalStatusView()
        case .companionTools: CompanionToolsSettingsPage()
        }
    }
}

/// Template icon for the native Settings toolbar.
/// ponytail: `Image(symairaIcon:)` (CoreKit 0.23.0) hands NSToolbar a non-template
/// NSImage that stays black in dark appearance (symaira-corekit#491). Drop this
/// helper for `Image(symairaIcon:)` once the pin includes the fix.
@MainActor
private func settingsTabIcon(_ icon: SymairaIcon) -> Image {
    let renderer = ImageRenderer(content: SymairaIconView(icon, size: 16).foregroundStyle(SymairaTokens.ink))
    renderer.scale = 3
    guard let image = renderer.nsImage else { return Image(symairaIcon: icon, size: 16) }
    image.isTemplate = true
    return Image(nsImage: image)
}

/// Appearance, vault basics, updates and the About block.
private struct GeneralSettingsPage: View {
    @EnvironmentObject var core: DeskCore
    @ObservedObject private var updates = DeskUpdateModel.shared
    @StateObject private var about: AboutModel

    init(symbrainLocation: @escaping @MainActor () -> ToolLocation) {
        _about = StateObject(
            wrappedValue: AboutModel(
                locateSymdesk: {
                    AboutLocator.symdesk(core: DeskCore.shared.tool?.location.url, isRemote: DeskCore.shared.isRemote)
                },
                locateSymbrain: symbrainLocation))
    }
    @AppStorage(DeskPreferenceKey.appearance) private var appearance: SymairaAppearance = .system
    @AppStorage(MeetPreferenceKey.menuBarEnabled) private var menuBarEnabled = false
    /// General is always present, so users without a vault service can still
    /// turn the Credentials area on and read its install hint (parity M19).
    @AppStorage(CredentialsPreferenceKey.areaMode) private var credentialsMode: CredentialsAreaMode = .automatic
    @ObservedObject private var credentials = CredentialsAreaState.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
                LegacyAgentNoticeView()
                SymairaFormSection(
                    "Appearance",
                    footer: "Applies to every SymDesk window."
                ) {
                    SymairaFormRow("Appearance", description: "Follow the system or keep SymDesk light or dark.") {
                        SymairaAppearancePicker(selection: $appearance)
                    }
                }
                SymairaFormSection(
                    "Recording",
                    footer: "Recording needs Microphone and Screen Recording permission. macOS asks for them only when you start a recording."
                ) {
                    SymairaFormRow(
                        "Show recording controls in the menu bar",
                        description: "Keeps Symaira Desktop running in the menu bar after you close its last window. While a recording is active the controls always appear."
                    ) {
                        Toggle(isOn: $menuBarEnabled) { EmptyView() }
                            .toggleStyle(.symairaSwitch)
                            .accessibilityLabel("Show recording controls in the menu bar")
                            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    }
                }
                DictationSettingsSection()
                SymairaFormSection("Credentials", footer: "The credential service is separate from the document vault. With Automatic the area appears when the pinned symvault binary is found.") {
                    SymairaFormRow(
                        "Show Credentials Area",
                        description: credentials.detected
                            ? "Vault service found."
                            : "Vault service not found. Choose Always Show to see the install hint."
                    ) {
                        SymairaSegmentedControl(
                            "Show Credentials Area", selection: $credentialsMode,
                            options: CredentialsAreaMode.allCases.map { (value: $0, label: $0.title) }
                        )
                        .frame(width: 300)
                    }
                }
                SymairaFormSection("Vault") {
                    SymairaFormRow("Location", description: core.vaultPath ?? "No vault configured") {
                        Button("Reveal in Finder") {
                            if let path = core.vaultPath {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                            }
                        }
                        .symairaButtonStyle(.secondary)
                        .disabled(core.vaultPath == nil)
                    }
                }
                DeskUpdatesSection(model: updates)
                DeskAboutSection(model: about)
            }
            .padding(SymairaSpacing.xLarge)
            .frame(maxWidth: SymairaMetrics.readableContentWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(SymairaTokens.canvas)
    }
}

/// Companion tool status with its own doctor report, since the Settings
/// window has no workspace model.
private struct CompanionToolsSettingsPage: View {
    @EnvironmentObject var core: DeskCore
    @State private var report: DoctorReport?

    var body: some View {
        CompanionToolsView(
            doctorReport: report,
            onDoctorRefresh: { await refresh() }
        )
        .task { await refresh() }
    }

    private func refresh() async {
        report = try? await core.getDoctorReport()
    }
}
