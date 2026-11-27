import SwiftUI
import SymairaTheme

/// Sidebar of the Credentials area: only the area switcher, the title and a
/// status line for the credential service. The area has a single page, so
/// there is no destination list or second navigation level.
struct CredentialsSidebarView: View {
    let areaSwitcher: AreaSwitcher?
    let showsLabels: Bool
    @ObservedObject private var credentials = CredentialsAreaState.shared

    var body: some View {
        VStack(alignment: showsLabels ? .leading : .center, spacing: SymairaSpacing.large) {
            areaSwitcher
            if showsLabels {
                Label {
                    Text("Credentials").symairaText(.heading)
                } icon: {
                    SymairaIconView(.productVault).foregroundStyle(SymairaTokens.ink2)
                }
                .padding(.horizontal, SymairaSpacing.small)
            } else {
                SymairaIconView(.productVault)
                    .foregroundStyle(SymairaTokens.ink2)
                    .frame(width: 32, height: 36)
                    .accessibilityLabel("Credentials")
            }
            Spacer(minLength: 0)
            Divider().overlay(SymairaTokens.line)
            let status = (
                label: credentials.detected ? "Vault service found" : "Vault service not found",
                tone: credentials.detected ? SymairaTone.positive : .warning
            )
            Group {
                if showsLabels {
                    SymairaStatusLabel(status.label, tone: status.tone)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, SymairaSpacing.small)
                } else {
                    SymairaStatusDot(tone: status.tone, accessibilityLabel: status.label)
                }
            }
            .help(status.label)
            .accessibilityIdentifier("symdesk-credentials-status")
        }
        .padding(SymairaSpacing.medium)
        .frame(maxHeight: .infinity)
    }
}

/// The single page of the Credentials area. The page itself talks only to
/// `symvault` through `VaultViewModel`; no vault data is persisted by the app.
struct CredentialsAreaContent: View {
    var body: some View {
        CredentialsPage()
    }
}
