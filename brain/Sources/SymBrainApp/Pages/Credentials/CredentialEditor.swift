import SwiftUI
import SymairaTheme
import SymBrainCore

/// Native sheet: empty replacements; approval can supply only a temporary
/// baseline. No values are placed in the list, title, messages, or pasteboard.
struct CredentialEditor: View {
    enum Target: Identifiable {
        case create, edit(VaultEntryDetail)
        var id: String {
            switch self { case .create: "create"; case .edit(let detail): "edit:\(detail.path)" }
        }
    }

    @ObservedObject var vm: VaultViewModel
    let target: Target
    @Environment(\.dismiss) private var dismiss
    @State private var draft = VaultEditDraft()
    @State private var path = ""
    @State private var action: Task<Void, Never>?
    @State private var attemptFinished = false
    @State private var showsClear = false

    private var edit: VaultEntryDetail? {
        if case .edit(let snapshot) = target { return snapshot }
        return nil
    }
    private var saveTitle: String { edit == nil ? "Create Credential" : "Save Changes" }
    private var busy: Bool { action != nil }
    private var reason: String? {
        if busy { return "Waiting for Symaira Vault." }
        if attemptFinished { return "Close the editor and reopen the credential before trying again." }
        if let error = vm.writeControlReason(edit == nil ? .create : .set) { return error }
        if let edit, vm.detail?.version != edit.version { return "This credential changed. Close the editor and reopen it." }
        if edit == nil, path.isEmpty { return "Enter the credential path." }
        if draft.changedFields.isEmpty { return "Enter at least one value to save." }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let edit {
                    Section("Fields") {
                        if edit.fields.allSatisfy({ $0.kind != "string" }) {
                            Text("This credential has no text fields to edit.").symairaText(.caption)
                        }
                        ForEach(edit.sortedFields.filter { $0.kind == "string" }) { field in
                            editorRow(field, snapshot: edit)
                        }
                    }
                } else {
                    Section("New Credential") {
                        TextField("Vault Path", text: $path, prompt: Text("work/service"))
                            .accessibilityLabel("New credential path")
                        ForEach(["username", "url", "password"], id: \.self) { field in
                            replacementField(field)
                        }
                    }
                }
                Section {
                    if vm.isAwaitingValue {
                        Text("Waiting for approval in Symaira Vault…").symairaText(.secondary)
                        Button("Cancel Request") { vm.cancelValueRequest() }
                            .help("Terminate this pending Symaira Vault request.")
                            .accessibilityLabel("Cancel value request")
                    }
                    if let error = vm.errorMessage {
                        SymairaNotice(message: [error, vm.errorDetail].compactMap { $0 }.joined(separator: "\n"), tone: .critical)
                    }
                    if let reason { Text(reason).symairaText(.caption) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(edit == nil ? "Create Credential" : "Edit Credential")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(busy ? "Stop Waiting" : "Close") {
                        if let action { action.cancel() }
                        else { dismiss() }
                    }
                    .accessibilityLabel(busy ? "Cancel credential change" : "Close credential editor")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveTitle, action: save)
                        .disabled(reason != nil)
                        .help(reason ?? "Save exactly the entered changes in Symaira Vault.")
                        .accessibilityLabel(reason.map { "\(saveTitle) unavailable: \($0)" } ?? saveTitle)
                }
            }
        }
        .frame(minWidth: 490, minHeight: 410)
        .interactiveDismissDisabled(busy)
        .confirmationDialog("Clear Field?", isPresented: $showsClear, presenting: vm.clearIntent) { intent in
            Button("Clear Field", role: .destructive) {
                run { await vm.confirmClear(intent) }
            }
            Button("Cancel", role: .cancel) { vm.dismissClear() }
        } message: { intent in
            Text("The \(intent.field) field will be removed, not replaced with an empty value.")
        }
        .onDisappear {
            action?.cancel()
            draft.discard()
            vm.dismissClear()
            vm.hideValues(reason: "editor_closed")
        }
    }

    private func replacementField(_ field: String) -> some View {
        let blocked = busy || vm.isAwaitingValue || attemptFinished
        return SecureField(field, text: Binding(
            get: { draft[field] ?? vm.revealedForEditing(field) ?? "" },
            set: { draft.change($0, field: field, revealed: vm.revealedForEditing(field)) }
        ))
        .disabled(blocked)
        .help(blocked ? "This field is not editable while the current request is pending or finished." : "Enter a replacement for \(field).")
        .accessibilityLabel(blocked ? "\(field) unavailable while the request is pending or finished" : "\(field) value")
    }

    private func editorRow(_ field: VaultFieldDescriptor, snapshot: VaultEntryDetail) -> some View {
        let revealReason = !field.revealable ? "This field cannot be revealed." : vm.valueControlReason(.reveal)
        let clearReason = busy || attemptFinished ? "Close and reopen the editor after this change." : vm.writeControlReason(.set)
        return VStack(alignment: .leading, spacing: SymairaSpacing.small) {
            if let revealed = vm.revealedForEditing(field.name) {
                Text(verbatim: revealed).symairaText(.monoSmall).textSelection(.disabled)
                    .accessibilityLabel("Temporarily revealed value")
            }
            replacementField(field.name)
            HStack {
                Button("Reveal to Edit") { vm.requestReveal(path: snapshot.path, field: field.name, forEditing: true) }
                    .disabled(revealReason != nil || busy || attemptFinished)
                    .help(revealReason ?? clearReason ?? "Use the system approval sheet to load only this field.")
                    .accessibilityLabel(revealReason.map { "Reveal \(field.name) unavailable: \($0)" } ?? "Reveal \(field.name) to edit")
                Button("Clear…", role: .destructive) {
                    vm.beginClear(path: snapshot.path, field: field.name, version: snapshot.version)
                    showsClear = vm.clearIntent != nil
                }
                    .disabled(clearReason != nil)
                    .help(clearReason ?? "Remove \(field.name) after confirmation.")
                    .accessibilityLabel(clearReason.map { "Clear \(field.name) unavailable: \($0)" } ?? "Clear \(field.name)")
            }
            if let reason = clearReason ?? revealReason { Text(reason).symairaText(.caption) }
        }
    }

    private func save() {
        guard reason == nil else { return }
        let pending = draft
        if let edit {
            run { await vm.saveEdits(path: edit.path, version: edit.version, draft: pending) }
        } else {
            let values = Dictionary(uniqueKeysWithValues: pending.changedFields.compactMap { field in
                pending[field].map { (field, $0) }
            })
            let submittedPath = path
            run { await vm.createEntry(path: submittedPath, values: values) }
        }
    }

    private func run(_ operation: @escaping @MainActor () async -> Bool) {
        guard action == nil else { return }
        draft.discard()
        action = Task { @MainActor in
            let completed = await operation()
            action = nil
            attemptFinished = true
            if completed { dismiss() }
        }
    }
}