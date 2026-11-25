import SwiftUI
import SymairaTheme
import SymBrainCore

extension CredentialsPage {
    /// The only pending state a value request shows. There is no retry after
    /// denial, cancellation or timeout: each approved value is one explicit click.
    var approvalWaiting: some View {
        HStack(spacing: SymairaSpacing.small) {
            ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
            Text("Waiting for approval in Symaira Vault…").symairaText(.bodyEmphasized)
            Spacer()
            Button("Cancel") { vm.cancelValueRequest() }
                .symairaButtonStyle(.secondary)
                .help("Stop waiting and terminate the pending Symaira Vault command.")
                .accessibilityLabel("Cancel value request")
        }
        .symairaCard()
        .accessibilityElement(children: .contain)
    }

    /// D3 controls are shown per field. Every disabled control carries its
    /// reason as help, caption and accessibility label (GUIDELINES STATE-6,
    /// A11Y-1). Values never go into the pasteboard from this slice.
    @ViewBuilder
    func valueControls(_ field: VaultFieldDescriptor, path: String) -> some View {
        if field.kind == "totp" || field.name == VaultValueClient.totpField {
            totpControls(field, path: path)
        } else if field.revealable {
            revealControls(field, path: path)
        } else {
            Text("This field cannot be revealed.").symairaText(.caption)
        }

        // COPY: the control exists only behind the advertised capability. The
        // installed CLI reports capabilities.copy = false, so it is absent in
        // this slice. `access copy` and the concealed pasteboard clearer arrive
        // with a later slice; there is no plain-pasteboard fallback here.
        if vm.canCopyValue {
            Button("Copy Value") {}
                .symairaButtonStyle(.secondary)
                .disabled(true)
                .help("Copy through Symaira Vault arrives with a later Desktop slice.")
                .accessibilityLabel("Copy Value unavailable: the copy command arrives in a later slice")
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
            if let reason { disabledReason(reason) }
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
            if let reason { disabledReason(reason) }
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
