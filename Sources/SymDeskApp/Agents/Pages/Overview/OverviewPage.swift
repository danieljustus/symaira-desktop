import SwiftUI
import SymairaTheme
import SymBrainCore

/// Overview: is the gateway healthy, and what needs attention first.
///
/// Screen card — Destination: Agents ▸ Overview. Job: see gateway health;
/// primary action only when the gateway is not initialized (Initialize).
/// Data: `symbrain version` + `symbrain doctor` (live, on open and ⌘R) and
/// the local audit log. States: running health checks, CLI not found,
/// doctor error with Retry. Density: dashboard. Platform: macOS workspace.
struct OverviewPage: View {
    let client: SymBrainClient
    /// Shows the Activity page (the host owns navigation).
    let openActivity: () -> Void
    /// Re-checks the CLI status line of the host after a refresh.
    let refreshStatus: @Sendable () async -> Void
    /// Shows the Harnesses page (the host owns navigation); `nil` hides the link.
    let openHarnesses: (() -> Void)?
    @Environment(\.symairaTopography) private var topography
    @StateObject var vm: DashboardViewModel
    @StateObject var activity: AuditViewModel

    @State var hasLoaded = false
    @State var isInitializing = false
    @State var initializeError: String?
    @State var folderError: String?
    @State var moduleSheet: ManagedModule?

    init(
        client: SymBrainClient, openActivity: @escaping () -> Void,
        refreshStatus: @escaping @Sendable () async -> Void = {},
        openHarnesses: (() -> Void)? = nil
    ) {
        self.client = client
        self.openActivity = openActivity
        self.refreshStatus = refreshStatus
        self.openHarnesses = openHarnesses
        _vm = StateObject(wrappedValue: DashboardViewModel(client: client))
        _activity = StateObject(wrappedValue: AuditViewModel(client: client))
    }

    var body: some View {
        SymairaPage(title: "Overview", subtitle: subtitle, maxWidth: PageWidth.dashboard) {
            Spacer()
            Button(action: refresh) {
                Label("Refresh", symairaIcon: .refresh)
            }
            .symairaButtonStyle(.secondary)
            .disabled(vm.isLoading)
        } content: {
            if vm.isBinaryNotFound {
                cliMissing
            } else {
                SymairaPageState(state: pageState, loading: "Running health checks…", retry: refresh) { report in
                    reportContent(report)
                }
            }
        }
        .task { await load() }
        .pageRefresh(refresh)
        .pagePrimaryAction(needsInitialization ? PageAction("Initialize Agents", isEnabled: !isInitializing) {
            Task { await initialize() }
        } : nil)
        .onChange(of: topographyState, initial: true) { _, state in topography?.state = state }
        .onDisappear { OverviewTopography.release(topography) }
        .sheet(item: $moduleSheet) { module in
            ModuleSheet(module: module, client: client) { moduleSheet = nil }
                .frame(width: 600, height: 620)
        }
    }

    private var subtitle: String {
        guard let version = vm.versionInfo else { return "Health of the agent-context gateway on this Mac" }
        let platform = [version.os, version.arch].compactMap { $0 }.joined(separator: "/")
        return platform.isEmpty ? "symbrain CLI \(version.version)" : "symbrain CLI \(version.version) on \(platform)"
    }

    private var pageState: SymairaPageLoadState<BrainDoctorReport> {
        PageLoad.state(
            hasLoaded: hasLoaded,
            error: vm.errorMessage, value: vm.doctorReport
        ).compactMapLoaded()
    }

    var needsInitialization: Bool {
        vm.doctorReport.map { !$0.config.exists } ?? false
    }

    private var topographyState: SymairaTopoState {
        OverviewTopography.state(
            isLoading: vm.isLoading, isInitializing: isInitializing,
            hasError: vm.errorMessage != nil || vm.isBinaryNotFound, needsInitialization: needsInitialization)
    }

    // MARK: - Loading

    func refresh() {
        Task { await load() }
    }

    private func load() async {
        async let doctor: Void = vm.refresh()
        async let calls: Void = activity.refresh()
        async let cli: Void = refreshStatus()
        _ = await (doctor, calls, cli)
        hasLoaded = true
    }

    func initialize() async {
        isInitializing = true
        initializeError = nil
        defer { isInitializing = false }
        do {
            _ = try await client.initialize()
            await vm.refresh()
        } catch {
            initializeError = formatError(error).message
        }
    }

    func createFolder(_ path: String) {
        folderError = nil
        do {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
            refresh()
        } catch {
            folderError = "Could not create \(path). Check the folder permissions and try again."
        }
    }

    // MARK: - CLI missing

    private var cliMissing: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            SymairaPageEmpty(
                icon: .productBrain,
                title: "Agents Unavailable",
                message: "Install symbrain with Homebrew, then check again. A custom path can be set in Settings."
            ) {
                VStack(spacing: SymairaSpacing.medium) {
                    CopyableCommandView("brew install danieljustus/tap/symbrain")
                        .frame(maxWidth: 420)
                    Button(action: refresh) {
                        Label("Check Again", symairaIcon: .refresh)
                    }
                    .symairaButtonStyle(.primary)
                }
            }
            SymairaNotice(title: "Searched Locations", message: client.binarySearchDiagnostic, tone: .neutral)
        }
    }
}

private extension SymairaPageLoadState {
    /// Unwraps an optional loaded value; a missing value keeps loading.
    func compactMapLoaded<Wrapped>() -> SymairaPageLoadState<Wrapped> where Value == Wrapped? {
        switch self {
        case .idle: .idle
        case .loading: .loading
        case .failed(let message): .failed(message)
        case .loaded(let value): value.map { .loaded($0) } ?? .loading
        }
    }
}
