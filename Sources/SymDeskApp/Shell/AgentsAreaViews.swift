import SwiftUI
import SymairaTheme

/// Sidebar of the Agents area: the area switcher, the area's name and one
/// status line with the reachability of `symbrain` (SHELL-6, STATE-4). The
/// area's destinations arrive with the pages (A2.3).
struct AgentsSidebarView: View {
    let areaSwitcher: AreaSwitcher?
    let showsLabels: Bool
    @ObservedObject private var connection = BrainConnection.shared
    @ObservedObject private var status = BrainConnection.shared.status

    var body: some View {
        VStack(alignment: showsLabels ? .leading : .center, spacing: SymairaSpacing.large) {
            areaSwitcher
            header
            Spacer(minLength: 0)
            Divider().overlay(SymairaTokens.line)
            statusLine
        }
        .padding(SymairaSpacing.medium)
        .frame(maxHeight: .infinity)
        // The probe lives in `AppStatus`, in its own task: a cancelled view
        // task cannot turn it into "unreachable".
        .task(id: connection.generation) { await connection.refreshStatus() }
    }

    @ViewBuilder
    private var header: some View {
        if showsLabels {
            Label {
                Text("Agents").symairaText(.heading)
            } icon: {
                SymairaIconView(.productBrain).foregroundStyle(SymairaTokens.ink2)
            }
            .padding(.horizontal, SymairaSpacing.small)
        } else {
            SymairaIconView(.productBrain)
                .foregroundStyle(SymairaTokens.ink2)
                .frame(width: 32, height: 36)
                .accessibilityLabel("Agents")
        }
    }

    private var statusLine: some View {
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
        .accessibilityIdentifier("symdesk-agents-status")
    }
}

/// Sidebar while the Workspace cannot show anything yet (no vault, core not
/// ready) but the switcher is visible: only the switcher, so the user can
/// move to Agents from the onboarding or the core state.
struct AreaOnlySidebarView: View {
    let areaSwitcher: AreaSwitcher?
    let showsLabels: Bool

    var body: some View {
        VStack(alignment: showsLabels ? .leading : .center, spacing: SymairaSpacing.large) {
            areaSwitcher
            Spacer(minLength: 0)
        }
        .padding(SymairaSpacing.medium)
        .frame(maxHeight: .infinity)
    }
}

/// Content of the Agents area. A2.2 has no pages: a Debug build shows an
/// empty state, a release build shows nothing (the area cannot be reached
/// there, `AgentsAreaGate`).
struct AgentsAreaContent: View {
    var body: some View {
        #if DEBUG
            SymairaEmptyState(
                icon: .productBrain,
                title: "No Content Yet",
                message: "The Agents pages arrive in a later update."
            )
            .frame(maxWidth: SymairaMetrics.readableContentWidth)
            .padding(SymairaSpacing.xLarge)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("symdesk-content-agents")
        #else
            EmptyView()
        #endif
    }
}
