import SwiftUI
import SymBrainCore
import SymairaTheme

/// The destinations of the Agents area (navigation draft section 2): the
/// read-mostly pages (A2.3) and the write pages Harnesses and Profiles
/// (A2.4). Credentials is its own area (A4), so it is neither listed nor
/// linked here.
enum AgentsDestination: String, CaseIterable, Identifiable, Hashable {
    case overview, harnesses, profiles, memory, skills, activity

    var id: String { rawValue }

    /// Per-window selection, persisted with `@SceneStorage`.
    static let storageKey = "desk.destination.agents"

    var title: String {
        switch self {
        case .overview: "Overview"
        case .harnesses: "Harnesses"
        case .profiles: "Profiles"
        case .memory: "Memory"
        case .skills: "Skills"
        case .activity: "Activity"
        }
    }

    var icon: SymairaIcon {
        switch self {
        case .overview: .dashboard
        case .harnesses: .terminal
        case .profiles: .shieldCheck
        case .memory: .productBrain
        case .skills: .library
        case .activity: .history
        }
    }

    /// The selection for a stored raw value; an unknown or missing one opens Overview.
    static func resolved(_ stored: String?) -> AgentsDestination {
        stored.flatMap(AgentsDestination.init(rawValue:)) ?? .overview
    }

    /// Ordered entries for `SymairaCommands` (⌘1 to ⌘6 while Agents is selected: one per destination).
    static var commandEntries: [(value: AgentsDestination, label: String)] {
        allCases.map { (value: $0, label: $0.title) }
    }

    /// Topography sits behind the overview only (SHELL-8, MOTION-1).
    var showsTopography: Bool { self == .overview }

    /// Whether the page needs the `symbrain` process. Activity reads the local
    /// audit log and works without it.
    var needsCLI: Bool { self != .activity }
}

/// Whether an Agents page can be shown, from the CLI status the sidebar
/// already displays (STATE-4: the error state sits where content would
/// start, never silent zeros). A page that needs `symbrain` does not start a
/// process against a binary the status line already reports as unusable.
enum AgentsReachability: Equatable {
    case reachable
    case notInstalled
    case notResponding(String)
    case invalidPath(String)

    static func resolve(_ state: AppStatus.State, destination: AgentsDestination) -> AgentsReachability {
        guard destination.needsCLI else { return .reachable }
        switch state {
        case .checking, .ready: return .reachable
        case .missing: return .notInstalled
        case .failed(let cause): return .notResponding(cause)
        case .invalidOverride(let reason): return .invalidPath(reason)
        }
    }
}

/// Sidebar of the Agents area (SHELL-3, SHELL-6): the area switcher, the
/// destinations and one status line with the reachability of `symbrain`.
struct AgentsSidebarView: View {
    let areaSwitcher: AreaSwitcher?
    let showsLabels: Bool
    @Binding var selection: AgentsDestination
    @ObservedObject private var connection = BrainConnection.shared
    @ObservedObject private var status = BrainConnection.shared.status

    var body: some View {
        VStack(alignment: showsLabels ? .leading : .center, spacing: SymairaSpacing.large) {
            areaSwitcher
            header

            ScrollView {
                VStack(spacing: SymairaSpacing.xSmall) {
                    ForEach(AgentsDestination.allCases) { item in
                        SymairaNavigationButton(
                            item.title, icon: item.icon, isSelected: selection == item, showsLabel: showsLabels
                        ) {
                            selection = item
                        }
                        .accessibilityIdentifier("symdesk-agents-nav-\(item.id)")
                    }
                }
                .padding(3)
            }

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

/// Content of the Agents area: the page of the selected destination, or the
/// unreachable state where `symbrain` cannot be used.
///
/// Screen card — Destination: Agents (area). Job: the pages' own; this view
/// only hosts them. Data: `BrainConnection` (client, status). States: each
/// page has loading, empty and error; this view adds unreachable (not
/// installed, not responding, path not usable) with Check Again and Settings.
/// Density: the pages'. Platform: macOS; keys `desk.destination.agents`.
struct AgentsAreaContent: View {
    @Binding var selection: AgentsDestination
    @ObservedObject private var connection = BrainConnection.shared
    @ObservedObject private var status = BrainConnection.shared.status

    var body: some View {
        Group {
            switch AgentsReachability.resolve(status.state, destination: selection) {
            case .reachable:
                page
            case let reason:
                AgentsUnreachableView(reason: reason, destination: selection)
            }
        }
        // A changed CLI path in Settings remounts the pages with fresh view
        // models instead of requiring a relaunch.
        .id(connection.generation)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("symdesk-content-agents-\(selection.id)")
    }

    @ViewBuilder
    private var page: some View {
        switch selection {
        case .overview:
            OverviewPage(
                client: connection.client, openActivity: { selection = .activity },
                refreshStatus: { await connection.refreshStatus() },
                openHarnesses: { selection = .harnesses })
        case .harnesses: HarnessesPage(client: connection.client)
        case .profiles: ProfilesPage(client: connection.client)
        case .memory: MemoryPage(client: connection.client)
        case .skills: SkillsPage(client: connection.client)
        case .activity: ActivityPage(client: connection.client)
        }
    }
}

/// The error state of an Agents page whose `symbrain` cannot be used: the
/// cause, the next step and the way to check again.
struct AgentsUnreachableView: View {
    let reason: AgentsReachability
    let destination: AgentsDestination
    @ObservedObject private var connection = BrainConnection.shared
    @Environment(\.openSettings) private var openSettings
    @Environment(\.symairaTopography) private var topography
    @AppStorage(DeskPreferenceKey.selectedSettingsTab) private var settingsTab: DeskSettingsTab = .general

    var body: some View {
        SymairaPage(title: destination.title, subtitle: "Agents cannot connect right now", maxWidth: PageWidth.dashboard) {
            Spacer()
        } content: {
            VStack(alignment: .leading, spacing: SymairaSpacing.medium) {
                SymairaPageEmpty(icon: .productBrain, title: title, message: message) {
                    VStack(spacing: SymairaSpacing.medium) {
                        if reason == .notInstalled {
                            CopyableCommandView("brew install danieljustus/tap/symaira").frame(maxWidth: 420)
                        }
                        HStack(spacing: SymairaSpacing.medium) {
                            Button {
                                Task {
                                    await connection.refreshStatus()
                                    connection.refreshDetection()
                                }
                            } label: {
                                Label("Check Again", symairaIcon: .refresh)
                            }
                            .symairaButtonStyle(.primary)
                            Button("Open Settings") {
                                settingsTab = .agents
                                openSettings()
                            }
                            .symairaButtonStyle(.secondary)
                        }
                    }
                }
                if reason == .notInstalled {
                    SymairaNotice(
                        title: "Searched Locations", message: connection.client.binarySearchDiagnostic, tone: .neutral)
                }
            }
        }
        .accessibilityIdentifier("symdesk-agents-unreachable")
        // The Overview that was here may have left "thinking" or "problem" on the
        // shared topography; this state sets none (review I2).
        .onAppear { OverviewTopography.release(topography) }
    }

    private var title: String {
        switch reason {
        case .notInstalled: "Agents Unavailable"
        case .notResponding: "Agents Not Responding"
        case .invalidPath: "Agents Path Not Usable"
        case .reachable: ""
        }
    }

    private var message: String {
        switch reason {
        case .notInstalled:
            "Agents needs Symaira. Install it with Homebrew, then check again. A custom path can be set in Settings."
        case .notResponding(let cause):
            (cause.hasSuffix(".") ? cause : cause + ".")
                + " Check that Symaira runs in a terminal (symaira agents version), or choose another file in Settings."
        case .invalidPath(let why):
            why + " Change it in Settings."
        case .reachable: ""
        }
    }
}
