import SwiftUI
import SymairaTheme
import SymBrainCore

/// Both entry and editor contexts use the same pending state. The entries
/// context does not render it when the editor owns the sheet.
struct CredentialApprovalPending: View {
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: SymairaSpacing.small) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text("Waiting for approval in Symaira Vault…").symairaText(.bodyEmphasized)
            Spacer()
            Button("Cancel", action: cancel)
                .symairaButtonStyle(.secondary)
                .help("Stop waiting and terminate the pending Symaira Vault command.")
                .accessibilityLabel("Cancel value request")
        }
        .symairaCard()
        .accessibilityElement(children: .contain)
    }
}

extension CredentialsPage {
    /// D3 controls are shown per field. Every disabled control carries its
    /// reason as help, caption and accessibility label (GUIDELINES STATE-6,
    /// A11Y-1). Only the Vault CLI can copy a credential value.
    @ViewBuilder
    func valueControls(_ field: VaultFieldDescriptor, path: String) -> some View {
        if field.kind == "totp" || field.name == VaultValueClient.totpField {
            totpControls(field, path: path)
        } else if field.revealable {
            revealControls(field, path: path)
        } else {
            Text("This field cannot be revealed.").symairaText(.caption)
        }

        if vm.canCopyValue, field.kind == "string", field.revealable {
            let reason = vm.valueControlReason(.copy)
            Button("Copy Value") { vm.requestCopy(path: path, field: field.name) }
                .symairaButtonStyle(.secondary)
                .disabled(reason != nil)
                .help(reason ?? "Copy this field through Symaira Vault after system approval.")
                .accessibilityLabel(reason.map { "Copy unavailable: \($0)" } ?? "Copy \(field.name)")
            if !vm.isAwaitingValue, let reason { disabledReason(reason) }
        }
    }

    @ViewBuilder
    private func revealControls(_ field: VaultFieldDescriptor, path: String) -> some View {
        let reason = vm.valueControlReason(.reveal)
        let visible = vm.visibleValue?.field == field.name
        HStack(spacing: SymairaSpacing.small) {
            if visible {
                Button("Hide Value") { vm.hideValues(reason: "manual") }
                    .symairaButtonStyle(.secondary)
                    .help("Hide the revealed value now.")
                    .accessibilityLabel("Hide revealed value")
            } else {
                Button("Reveal") { vm.requestReveal(path: path, field: field.name) }
                    .symairaButtonStyle(.secondary)
                    .disabled(reason != nil)
                    .help(reason ?? "Reveal this field after approval in Symaira Vault.")
                    .accessibilityLabel(reason.map { "Reveal unavailable: \($0)" } ?? "Reveal \(field.name)")
            }
            if !vm.isAwaitingValue, let reason { disabledReason(reason) }
        }
        if visible, let remaining = vm.remainingSeconds {
            Text("Visible for \(remaining)s").symairaText(.caption)
        }
    }

    @ViewBuilder
    private func totpControls(_ field: VaultFieldDescriptor, path: String) -> some View {
        let reason = vm.valueControlReason(.totp)
        let visible = vm.visibleValue?.field == field.name && vm.visibleValue?.kind == .totp
        HStack(spacing: SymairaSpacing.small) {
            if visible {
                // A new code is always an explicit click; the countdown below
                // only updates local text and never re-requests a code.
                Button("New Code") { vm.requestTotp(path: path) }
                    .symairaButtonStyle(.secondary)
                    .disabled(reason != nil || vm.isAwaitingValue)
                    .help(reason ?? "Ask Symaira Vault for one more code after a new approval.")
                    .accessibilityLabel(reason.map { "New code unavailable: \($0)" } ?? "Request a new TOTP code")
                Button("Hide Code") { vm.hideValues(reason: "manual") }
                    .symairaButtonStyle(.secondary)
                    .help("Hide the code now.")
                    .accessibilityLabel("Hide TOTP code")
            } else {
                Button("Get Code") { vm.requestTotp(path: path) }
                    .symairaButtonStyle(.secondary)
                    .disabled(reason != nil)
                    .help(reason ?? "Generate a code after approval in Symaira Vault.")
                    .accessibilityLabel(reason.map { "Code unavailable: \($0)" } ?? "Generate a TOTP code")
            }
            if !vm.isAwaitingValue, let reason { disabledReason(reason) }
        }
        if visible, let remaining = vm.remainingSeconds {
            Text("Remaining \(remaining)s · a new code needs a new approval")
                .symairaText(.caption)
        }
    }

    private func disabledReason(_ reason: String) -> some View {
        Text(reason).symairaText(.caption).accessibilityLabel("Unavailable: \(reason)")
    }
}
