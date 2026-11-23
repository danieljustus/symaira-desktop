import SwiftUI
import SymairaTheme
import SymBrainCore

/// Harnesses: connect Agents to agent harnesses and sync them.
///
/// Screen card — Destination: Agents ▸ Harnesses (2 of 6). Job: keep
/// harnesses in sync; primary action Sync Harnesses (dry run by default).
/// Data: `symbrain doctor` harness list, `symbrain profile list`, `symbrain
/// sync` on demand only (never on open), in a folder the user chose. States:
/// loading harnesses, no harness detected, doctor error with Retry, sync
/// error inline, no sync folder chosen or the folder missing (sync disabled,
/// explained); the area adds unreachable. Writes: a live sync, an install
/// over an existing config and an uninstall each need their alert with the
/// verb in the button. Density: rows in cards. Platform: macOS; preference
/// keys `brain.syncDryRun` (default on) and `brain.syncProjectDirectory`
/// (no default) in `AgentsPreferenceKey`.
struct HarnessesPage: View {
    let client: SymBrainClient

    @AppStorage private var dryRun: Bool
    @AppStorage private var storedProject: String
    @StateObject var vm: HarnessesViewModel
    @StateObject var sync: SyncViewModel

    @State private var hasLoaded = false
    @State var preview: HarnessPreview?
    @State var pendingInstall: PendingInstall?
    @State var pendingUninstall: HarnessStatus?
    @State private var confirmLiveSync = false
    /// Bumped when the app becomes active, so a folder that vanished while
    /// the app was in the background is noticed (the status is read from the
    /// file system on every evaluation).
    @State private var folderCheck = 0

    /// - Parameter defaults: where the page keeps its two preferences. The app
    ///   uses the standard domain; a test passes an isolated one.
    init(client: SymBrainClient, defaults: UserDefaults = .standard) {
        self.client = client
        _dryRun = AppStorage(wrappedValue: true, AgentsPreferenceKey.syncDryRun, store: defaults)
        _storedProject = AppStorage(wrappedValue: "", AgentsPreferenceKey.syncProjectDirectory, store: defaults)
        _vm = StateObject(wrappedValue: HarnessesViewModel(client: client))
        let syncModel = SyncViewModel(
            client: client, projectDirectory: AgentsPreferenceKey.storedSyncProjectDirectory(in: defaults))
        syncModel.dryRun = AgentsPreferenceKey.isSyncDryRun(in: defaults)
        _sync = StateObject(wrappedValue: syncModel)
    }

    var body: some View {
        SymairaPage(
            title: "Harnesses",
            subtitle: "Connect Agents to your harnesses and push instructions and skills",
            maxWidth: PageWidth.dashboard
        ) {
            Toggle("Dry Run", isOn: $dryRun)
                .toggleStyle(.symairaSwitch)
                .disabled(sync.isLiveRunning)
                .help("Preview what a sync would write without writing it")
            Spacer()
            Button(action: refresh) { Label("Refresh", symairaIcon: .refresh) }
                .symairaButtonStyle(.secondary)
                .disabled(vm.isLoading)
            Button(action: startSync) { Label("Sync Harnesses", symairaIcon: .sync) }
                .symairaButtonStyle(.primary)
                .disabled(!canStartSync)
                .help(canStartSync ? "Sync harnesses in \(sync.projectDirectory ?? "")" : syncDisabledReason)
        } content: {
            VStack(alignment: .leading, spacing: SymairaSpacing.large) {
                syncFolderSection
                SymairaPageState(state: pageState, loading: "Loading harnesses…", retry: refresh) { harnesses in
                    loaded(harnesses)
                }
            }
        }
        .task {
            await vm.refresh()
            hasLoaded = true
        }
        .pageRefresh(refresh)
        .pagePrimaryAction(PageAction("Sync Harnesses", isEnabled: canStartSync, perform: startSync))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            folderCheck += 1
        }
        .onChange(of: storedProject) { _, value in
            sync.selectProject(value)
        }
        .onChange(of: dryRun) { _, value in
            sync.dryRun = value
            // Entering dry run refreshes the preview; leaving it only clears
            // the stale preview and never writes (#148).
            Task { await sync.dryRunChanged(to: value) }
        }
        .sheet(item: $preview) { request in
            HarnessPreviewSheet(request: request, client: client, profiles: validProfiles) { preview = nil }
                .frame(width: 600, height: 520)
        }
        .alert(
            "Replace the \(pendingInstall?.harness.name ?? "") Configuration?",
            isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }),
            presenting: pendingInstall
        ) { request in
            Button(HarnessInstallPolicy.installVerb, role: .destructive) {
                Task { await vm.install(harness: request.harness.name, profile: request.profile, dryRun: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("Installing profile \(request.profile) rewrites \(request.harness.configPath).")
        }
        .alert(
            "Uninstall Agents from \(pendingUninstall?.name ?? "")?",
            isPresented: Binding(get: { pendingUninstall != nil }, set: { if !$0 { pendingUninstall = nil } }),
            presenting: pendingUninstall
        ) { harness in
            Button(HarnessInstallPolicy.uninstallVerb, role: .destructive) {
                Task { await vm.uninstall(harness: harness.name, dryRun: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { harness in
            Text("This removes the symbrain entry from \(harness.configPath).")
        }
        .alert("Run a Live Sync?", isPresented: $confirmLiveSync) {
            Button(HarnessInstallPolicy.liveSyncVerb, role: .destructive) {
                sync.confirmLiveSync()
                Task { await sync.sync() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(HarnessInstallPolicy.liveSyncMessage(projectDirectory: sync.projectDirectory ?? ""))
        }
    }

    private var pageState: SymairaPageLoadState<[HarnessStatus]> {
        PageLoad.state(hasLoaded: hasLoaded, error: vm.errorMessage, value: vm.harnesses)
    }

    var validProfiles: [ProfileSummary] {
        vm.profiles.filter { $0.error == nil }
    }

    private func refresh() {
        Task { await vm.refresh() }
    }

    /// A sync can start with an existing chosen folder and nothing running.
    /// `folderCheck` only makes this re-evaluate after the app was active again.
    private var canStartSync: Bool {
        _ = folderCheck
        return sync.canSync && !sync.isLoading
    }

    private var syncDisabledReason: String {
        switch sync.projectStatus {
        case .notChosen: "Choose a sync folder first"
        case .missing: "The sync folder no longer exists; choose another"
        case .ready: "A sync is running"
        }
    }

    private func chooseFolder() {
        guard !sync.isLiveRunning,
            let path = SyncFolderPicker.choose(startingAt: sync.projectDirectory)
        else { return }
        // The stored value drives `selectProject` through `onChange`; the
        // direct call keeps the model right when the value did not change.
        if sync.selectProject(path) { storedProject = path }
    }

    /// A preview runs at once; a live sync only ever starts from its alert.
    private func startSync() {
        guard canStartSync else { return }
        if sync.canSyncImmediately {
            Task { await sync.sync() }
        } else {
            confirmLiveSync = true
        }
    }

    // MARK: - Sync folder

    /// Where Sync Harnesses writes. No default: nothing syncs, dry run
    /// included, until the user chose an existing folder.
    @ViewBuilder
    private var syncFolderSection: some View {
        let _ = folderCheck
        let status = sync.projectStatus
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            switch status {
            case .notChosen:
                SymairaNotice(
                    title: "Choose a Sync Folder",
                    message: "Sync Harnesses writes instruction files such as AGENTS.md and CLAUDE.md into one folder. Choose it to enable Dry Run and Sync.",
                    tone: .warning
                )
            case .missing(let path):
                SymairaNotice(
                    title: "Sync Folder Not Found",
                    message: "\(path) no longer exists. Choose another folder to enable Dry Run and Sync.",
                    tone: .warning
                )
            case .ready:
                EmptyView()
            }
            SymairaFormSection("Sync Folder", footer: "Instruction files such as AGENTS.md and CLAUDE.md are previewed and written in this folder, never in the app's own working directory. "
                + "The skills part of a sync still reads its disabled-target list (.symskills.toml) from the app's working directory; that is a known limit.") {
                SymairaFormRow("Project Folder", description: folderDescription(status)) {
                    Button(action: chooseFolder) { Text(status == .notChosen ? "Choose…" : "Change…") }
                        .symairaButtonStyle(.secondary)
                        .disabled(sync.isLiveRunning)
                        .help(sync.isLiveRunning ? "A live sync is running in this folder" : "Choose the folder Sync Harnesses writes into")
                }
            }
        }
    }

    private func folderDescription(_ status: SyncProjectStatus) -> String {
        switch status {
        case .notChosen: "No folder chosen"
        case .missing(let path): "\(path) (not found)"
        case .ready(let path): path
        }
    }

    // MARK: - Loaded

    @ViewBuilder
    private func loaded(_ harnesses: [HarnessStatus]) -> some View {
        let installable = harnesses.filter(\.supportsMcpInstall)
        let instructionOnly = harnesses.filter { !$0.supportsMcpInstall }
        VStack(alignment: .leading, spacing: SymairaSpacing.large) {
            if !dryRun {
                SymairaNotice(
                    title: "Live Sync Is On",
                    message: "Sync Harnesses writes instruction files into \(sync.projectDirectory ?? "the folder you choose") after you confirm it. Dry Run stays off across launches until you turn it back on.",
                    tone: .warning
                )
            }
            if let result = vm.operationResult {
                SymairaNotice(message: result, tone: .positive) { vm.operationResult = nil }
            }
            if harnesses.isEmpty {
                SymairaPageEmpty(
                    icon: .terminal,
                    title: "No Harnesses Detected",
                    message: "Install a supported harness such as Claude Code, Codex or Cursor, then refresh."
                )
            } else if !installable.isEmpty {
                SymairaFormSection("MCP Harnesses", footer: "Each harness reaches the state cores through the profile it was installed with.") {
                    ForEach(Array(installable.enumerated()), id: \.element.name) { index, harness in
                        if index > 0 { SymairaFormDivider() }
                        harnessRow(harness)
                    }
                }
            }
            if !instructionOnly.isEmpty {
                SymairaFormSection("Skills and Instructions Only", footer: "These harnesses take no MCP entry; Sync Harnesses still updates them.") {
                    ForEach(Array(instructionOnly.enumerated()), id: \.element.name) { index, harness in
                        if index > 0 { SymairaFormDivider() }
                        SymairaFormRow(harness.name, description: harness.configPath)
                    }
                }
            }
            syncResults
        }
    }
}

/// A preview run captured at the moment of the tap (#83), so the sheet is
/// always built from this value rather than from stale view state.
struct HarnessPreview: Identifiable {
    let id = UUID()
    let harness: String
    let isInstall: Bool
}

/// An install over an existing config, waiting for confirmation (#75).
struct PendingInstall: Identifiable {
    let id = UUID()
    let harness: HarnessStatus
    let profile: String
}
