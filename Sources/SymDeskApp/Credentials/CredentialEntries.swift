import SwiftUI
import SymairaTheme
import SymBrainCore

extension CredentialsPage {
    // MARK: - Entries

    var entriesSection: some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
            if vm.isAwaitingValue && editor == nil { CredentialApprovalPending(cancel: vm.cancelValueRequest) }
            if let receipt = vm.copyReceipt {
                SymairaNotice(
                    title: "Copied by Symaira Vault",
                    message: receipt.clearerStarted
                        ? "Copy \(receipt.copyID) expires at \(receipt.expiresAt.formatted(date: .omitted, time: .standard))."
                        : "Vault could not start its clipboard timer. The app requested an immediate clear.",
                    tone: receipt.clearerStarted ? .positive : .neutral
                )
            }
            HStack(spacing: SymairaSpacing.medium) {
                TextField("Search credentials", text: $vm.searchText)
                    .textFieldStyle(.symaira)
                    .onSubmit { Task { await vm.loadEntries() } }
                Button("Search") { Task { await vm.loadEntries() } }
                    .symairaButtonStyle(.secondary)
                if vm.valueControlsAvailable {
                    let reason = vm.writeControlReason(.create)
                    Button("Create Credential…") { vm.clearError(); editor = .create }
                        .symairaButtonStyle(.primary)
                        .disabled(reason != nil)
                        .help(reason ?? "Add a new credential to Symaira Vault.")
                        .accessibilityLabel(reason.map { "Create unavailable: \($0)" } ?? "Create Credential")
                }
            }
            if vm.valueControlsAvailable, !vm.isAwaitingValue, let reason = vm.writeControlReason(.create) {
                Text(reason).symairaText(.caption)
            }
            if vm.isLoading && vm.entries.isEmpty {
                SymairaPageState(state: SymairaPageLoadState<Void>.loading, loading: "Loading credentials…", retry: refresh) { _ in
                    EmptyView()
                }
            } else if vm.entries.isEmpty {
                SymairaPageEmpty(
                    icon: .key,
                    title: vm.searchText.isEmpty ? "No Credentials" : "No Matching Credentials",
                    message: vm.searchText.isEmpty
                        ? "Create a credential or import one from a file."
                        : "Nothing matches this search. Try part of the path instead."
                )
            } else {
                HStack(alignment: .top, spacing: SymairaSpacing.medium) {
                    entryTable
                    entryDetail.frame(width: 320)
                }
            }
        }
    }

    private var selection: Binding<String?> {
        Binding(
            get: { vm.selectedPath },
            set: { path in
                guard let path, path != vm.selectedPath else { return }
                Task { await vm.select(path: path) }
            }
        )
    }

    private var entryTable: some View {
        Table(vm.entries.sorted(using: entrySort), selection: selection, sortOrder: $entrySort) {
            TableColumn("Credential", value: \.path) { entry in
                VStack(alignment: .leading, spacing: SymairaSpacing.xSmall) {
                    Text(verbatim: entry.title).symairaText(.bodyEmphasized)
                    Text(verbatim: entry.path).symairaText(.monoSmall)
                }
            }
            TableColumn("Type") { entry in
                Text(verbatim: entry.type ?? "—").symairaText(.secondary)
            }
            .width(min: 80, ideal: 110)
        }
        .contextMenu(forSelectionType: VaultEntrySummary.ID.self) { paths in
            if let path = paths.first {
                Button("Copy Path") { Pasteboard.copy(path) }
                Divider()
                Button("Delete Credential…", role: .destructive) { deletePath = path }
            }
        }
        .onDeleteCommand {
            if let path = vm.selectedPath { deletePath = path }
        }
        .clipShape(RoundedRectangle(cornerRadius: SymairaRadius.card, style: .continuous))
    }

    @ViewBuilder
    private var entryDetail: some View {
        if let detail = vm.detail {
            ScrollView {
                VStack(alignment: .leading, spacing: SymairaSpacing.small) {
                    Text(verbatim: detail.path).symairaText(.heading).textSelection(.enabled)
                    if let type = summary(for: detail.path)?.type, !type.isEmpty {
                        DetailRow(label: "Type", value: type)
                    }
                    if let hint = summary(for: detail.path)?.usageHint, !hint.isEmpty {
                        DetailRow(label: "Usage", value: hint)
                    }
                    DetailRow(label: "Fields", value: "\(detail.fieldCount)")
                    SymairaFormDivider()
                    ForEach(detail.sortedFields) { field in
                        fieldRow(field, path: detail.path)
                    }
                    HStack(spacing: SymairaSpacing.medium) {
                        if vm.valueControlsAvailable {
                            let reason = vm.writeControlReason(.set)
                            Button("Edit…") { vm.hideValues(reason: "editor_opened"); vm.clearError(); editor = .edit(detail) }
                                .symairaButtonStyle(.secondary)
                                .disabled(reason != nil)
                                .help(reason ?? "Edit this credential's text fields.")
                                .accessibilityLabel(reason.map { "Edit unavailable: \($0)" } ?? "Edit Credential")
                        }
                        Button("Delete…", role: .destructive) { deletePath = detail.path }
                            .symairaButtonStyle(.secondary)
                            .disabled(vm.isDeleting)
                            .help(vm.isDeleting ? "Deleting this credential." : "Delete this credential after a confirmation.")
                        if vm.isDeleting {
                            // STATE-6/ACTION-7: the disabled Delete states what
                            // it is doing and the long mutation can be cancelled.
                            ProgressView("Deleting…")
                                .controlSize(.small)
                            Button("Cancel") { deleteTask?.cancel() }
                                .symairaButtonStyle(.secondary)
                                .help("Stop waiting and terminate the symvault delete.")
                        }
                    }
                    .padding(.top, SymairaSpacing.small)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .symairaCard()
        } else if let summary = vm.entries.first(where: { $0.path == vm.selectedPath }) {
            VStack(alignment: .leading, spacing: SymairaSpacing.small) {
                Text(verbatim: summary.path).symairaText(.heading).textSelection(.enabled)
                Text("Values are released one at a time by an approval in Symaira Vault.").symairaText(.secondary)
                SymairaFormDivider()
                if let type = summary.type, !type.isEmpty { DetailRow(label: "Type", value: type) }
                if let hint = summary.usageHint, !hint.isEmpty { DetailRow(label: "Usage", value: hint) }
                if let count = summary.fieldCount { DetailRow(label: "Fields", value: "\(count)") }
                if let autoRotate = summary.autoRotate { DetailRow(label: "Auto-Rotate", value: autoRotate ? "On" : "Off") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .symairaCard()
        } else {
            SymairaEmptyState(
                icon: .sidebar,
                title: "No Credential Selected",
                message: "Select a credential to see its fields. Values are released one at a time by an approval in Symaira Vault."
            )
            .symairaCard()
        }
    }

    private func summary(for path: String) -> VaultEntrySummary? {
        vm.entries.first { $0.path == path }
    }

    /// One field row: the name, the kind and a masked placeholder. D3 adds an
    /// explicit reveal/TOTP control behind the D1 gate; the released value is
    /// shown here only inside the bounded display window (§7.4 D3).
    private func fieldRow(_ field: VaultFieldDescriptor, path: String) -> some View {
        VStack(alignment: .leading, spacing: SymairaSpacing.xSmall) {
            HStack(alignment: .firstTextBaseline, spacing: SymairaSpacing.small) {
                Text(verbatim: field.name)
                    .symairaText(.secondary)
                    .frame(width: 100, alignment: .leading)
                if let visible = vm.visibleReadValue, visible.field == field.name {
                    Text(verbatim: visible.text)
                        .symairaText(.monoSmall)
                        .textSelection(.disabled)
                        .accessibilityLabel(field.kind == "totp" ? "TOTP code" : "Revealed value")
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(verbatim: String(repeating: "•", count: 12))
                        .accessibilityLabel("Hidden value")
                        .symairaText(.monoSmall)
                        .foregroundStyle(SymairaTokens.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(verbatim: field.kind).symairaText(.caption)
            }
            valueControls(field, path: path)
        }
    }
}
