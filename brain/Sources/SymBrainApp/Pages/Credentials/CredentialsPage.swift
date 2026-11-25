import AppKit
import SwiftUI
import SymairaTheme
import SymBrainCore

/// Credentials: the metadata of the secrets in Symaira Vault, plus D3's
/// approved one-time reveal/TOTP display.
///
/// Screen card — Destination: Credentials (6 of 7). Job: find a credential and
/// confirm its structure; primary action Delete Credential, while Create stays
/// in the vault CLI until slice D4. Data: the separate `symvault` process —
/// `access status` for the value-surface decision, `list` and path-scoped
/// `search` for the entries, `access fields` for one entry's names and kinds
/// (never a value), `delete` for removal, plus approvals and intake. Values
/// themselves (reveal and one-time codes) are released by D3 behind the D1
/// gate, shown for a bounded window and hidden on inactive window/scene/lock.
/// States:
/// connecting, symvault not installed, locked, error with retry, no entries /
/// no match, value surface refused with the "Update Symaira Vault" notice.
/// Density: sortable table with a detail column. Platform: macOS workspace.
/// Broker calls moved to Activity.
struct CredentialsPage: View {
    enum Section: String, CaseIterable, Hashable {
        case entries, requests, importing

        var title: String {
            switch self {
            case .entries: "Entries"
            case .requests: "Requests"
            case .importing: "Import"
            }
        }
    }

    @StateObject var vm = VaultViewModel(requestBudget: .application, copyRecovery: .application)
    @State var editor: CredentialEditor.Target?
    @State var section: Section = .entries
    @State var deletePath: String?
    @State var deleteTask: Task<Void, Never>?
    @State var entrySort = [KeyPathComparator(\VaultEntrySummary.path)]
    @FocusState private var passphraseFocused: Bool
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        SymairaPage(
            title: "Credentials",
            subtitle: "Secrets in Symaira Vault, released one approval at a time",
            scrolls: false,
            maxWidth: PageWidth.table
        ) {
            if vm.isReady {
                SymairaSegmentedControl(
                    "Credentials section", selection: $section,
                    options: Section.allCases.map { (value: $0, label: $0.title) }
                )
            }
            Spacer()
            if vm.isLoading {
                // STATE-6: the disabled Refresh says why it cannot be pressed.
                Text("Refreshing…").symairaText(.caption)
            }
            if vm.isReady {
                Button(action: { Task { await vm.lock() } }) { Label("Lock Vault", symairaIcon: .lock) }
                    .symairaButtonStyle(.secondary)
            }
            SymairaIconButton("Refresh", icon: .refresh, action: refresh)
                .disabled(vm.isLoading)
                .help(vm.isLoading ? "Refreshing the vault status." : "Re-run the vault status check.")
        } content: {
            content
        }
        .task { await vm.refresh() }
        .pageRefresh(refresh)
        // D3: every loss of focus hides the value, including a scene-phase
        // change and a lock (the VM hides on lock itself).
        .onChange(of: scenePhase) { _, phase in
            vm.setValuePresentationActive(phase == .active && NSApp.isActive)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            vm.setValuePresentationActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            vm.setValuePresentationActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            vm.setValuePresentationActive(NSApp.isActive)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            vm.setValuePresentationActive(NSApp.keyWindow != nil)
        }
        .onChange(of: section) { _, _ in vm.hideValues(reason: "section_changed") }
        .onDisappear {
            vm.cancelUnlock()
            vm.hideValues(reason: "page_closed")
        }
        .sheet(item: $editor) { target in
            CredentialEditor(vm: vm, target: target)
        }
        .confirmationDialog(
            "Delete \(deletePath ?? "")?",
            isPresented: Binding(get: { deletePath != nil }, set: { if !$0 { deletePath = nil } }),
            presenting: deletePath
        ) { path in
            Button("Delete Credential", role: .destructive) {
                deleteTask = Task { await vm.deleteEntry(path: path) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The credential is removed from the vault, and agents can no longer request it.")
        }
    }

    func refresh() {
        Task { await vm.refresh() }
    }

    @ViewBuilder
    private var content: some View {
        switch vm.availability {
        case .checking:
            SymairaPageState(state: SymairaPageLoadState<Void>.loading, loading: "Connecting to the vault…", retry: refresh) { _ in
                EmptyView()
            }
        case .missing:
            SymairaPageEmpty(
                icon: .productVault,
                title: "Symaira Vault Not Installed",
                message: "Credentials live in the separate symvault service. Install it, then refresh this page."
            ) {
                CopyableCommandView(vm.homebrewCommand).frame(maxWidth: 420)
            }
        case .failed(let message):
            SymairaPageState(state: SymairaPageLoadState<Void>.failed(message), loading: "", retry: refresh) { _ in
                EmptyView()
            }
        case .locked:
            unlock
        case .ready:
            VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
                notices
                switch section {
                case .entries: entriesSection
                case .requests: requestsSection
                case .importing: importSection
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    @ViewBuilder
    private var notices: some View {
        if let error = vm.errorMessage {
            SymairaNotice(
                message: [error, vm.errorDetail].compactMap { $0 }.joined(separator: "\n"),
                tone: .critical
            ) { vm.clearError() }
        } else if let status = vm.statusMessage {
            SymairaNotice(message: status, tone: .positive) { vm.statusMessage = nil }
        }
        // D1: while the handshake refuses the value surface, every value
        // control stays hidden and this hint names what has to change.
        if vm.isReady, let blocker = vm.valueAccess.blocker {
            SymairaNotice(
                title: "Update Symaira Vault",
                message: blocker.reason,
                tone: .warning
            )
        }
    }

    // MARK: - Locked

    private var unlock: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            SymairaFormSection(
                "Unlock Vault",
                footer: vm.presenceConfigured
                    ? "Verify your presence in the system approval sheet."
                    : "The passphrase goes to symvault over standard input. Symaira Brain never stores it."
            ) {
                if !vm.presenceConfigured {
                    SymairaFormRow("Passphrase") {
                        SecureField("Vault passphrase", text: $vm.passphrase)
                            .textFieldStyle(.symaira(isFocused: passphraseFocused))
                            .focused($passphraseFocused)
                            .frame(width: 260)
                            .onSubmit(vm.startUnlock)
                    }
                    SymairaFormDivider()
                }
                SymairaFormRow("Stay Unlocked For") {
                    SymairaSegmentedControl(
                        "Session length", selection: $vm.sessionTTL,
                        options: [
                            (value: "5m", label: "5 min"), (value: "15m", label: "15 min"),
                            (value: "1h", label: "1 hour"), (value: "8h", label: "8 hours"),
                        ]
                    )
                }
            }
            HStack(spacing: SymairaSpacing.medium) {
                let reason = vm.unlockReason
                Button(action: vm.startUnlock) {
                    Label(vm.isUnlocking ? "Unlocking…" : "Unlock Vault", symairaIcon: .unlock)
                }
                .symairaButtonStyle(.primary)
                .disabled(reason != nil)
                .help(reason ?? "Unlock this credential vault.")
                .accessibilityLabel(reason.map { "Unlock unavailable: \($0)" } ?? "Unlock Vault")
                if vm.isUnlocking {
                    Text(vm.presenceConfigured ? "Waiting for approval in Symaira Vault…" : "Unlocking the vault…")
                        .symairaText(.caption)
                    Button("Cancel Unlock", action: vm.cancelUnlock)
                        .symairaButtonStyle(.secondary)
                        .help("Terminate the pending unlock request.")
                        .accessibilityLabel("Cancel vault unlock")
                } else if let reason {
                    Text(reason).symairaText(.caption)
                }
            }
            if let error = vm.errorMessage {
                SymairaNotice(
                    title: "Vault Still Locked",
                    message: [error, vm.errorDetail].compactMap { $0 }.joined(separator: "\n"),
                    tone: .critical
                )
            }
        }
        .frame(maxWidth: SymairaMetrics.readableContentWidth, alignment: .leading)
        .onAppear { passphraseFocused = true }
    }
}
