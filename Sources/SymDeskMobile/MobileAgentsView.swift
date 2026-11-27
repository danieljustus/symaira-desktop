import SwiftUI
import SymairaTheme
import SymairaToolKit
import UIKit

/// Preference key of the Agents area. Same spelling and value set as the macOS
/// app (`AgentsPreferenceKey.areaMode`, `AgentsAreaMode`): `automatic`
/// (default), `on`, `off`. Standard defaults domain, not the App Group.
enum MobileAgentsPreference {
    static let areaModeKey = "agents.areaMode"

    /// The Agents entry in Settings exists only when the user turned the area
    /// on. iOS has no `symbrain` and no harness configuration, so there is no
    /// detection: an absent value, `automatic`, `off` or anything unknown all
    /// hide it.
    static func isAgentsVisible(rawMode: String?) -> Bool {
        rawMode == "on"
    }

    static func isAgentsVisible(in defaults: UserDefaults) -> Bool {
        isAgentsVisible(rawMode: defaults.string(forKey: areaModeKey))
    }
}

/// One row in Settings that pushes the Agents screen. Not a tab (the tab bar
/// stays at five); shown only while `agents.areaMode == on`.
struct MobileAgentsSettingsRow: View {
    var body: some View {
        NavigationLink {
            MobileAgentsView()
        } label: {
            HStack(spacing: SymairaSpacing.medium) {
                SymairaIconView(.productBrain, size: 20)
                    .foregroundStyle(SymairaTokens.ink2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: SymairaSpacing.xSmall) {
                    Text("Agents").symairaText(.bodyEmphasized)
                    Text("How agents use Symaira, and how to set them up on your Mac")
                        .symairaText(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: SymairaSpacing.small)
                SymairaIconView(.forward, size: 14)
                    .foregroundStyle(SymairaTokens.ink3)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .symairaCard(padding: 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-agents-row")
    }
}

/// The read-only Agents screen: what the agent layer is, which Symaira tools
/// exist, and how to set it up on a Mac. Static content, no loading or error
/// state; adapted from the standalone Symaira Brain iOS companion.
struct MobileAgentsView: View {
    private struct Step: Identifiable {
        let id: Int
        let title: String
        let command: String?
        let note: String?
    }

    private let steps = [
        Step(id: 1, title: "Install the CLI", command: "brew install danieljustus/tap/symaira", note: nil),
        Step(id: 2, title: "Initialize", command: "symaira agents init", note: nil),
        Step(id: 3, title: "Check Health", command: "symaira agents doctor", note: nil),
        Step(id: 4, title: "Connect a Harness", command: "symaira agents install --harness claude --profile personal", note: nil),
        Step(id: 5, title: "Verify", command: "symaira agents doctor", note: "The harness now shows as installed."),
        Step(id: 6, title: "Restart the Harness", command: nil, note: "Reload the MCP connections in your harness."),
    ]

    var body: some View {
        MobileBackdrop {
            ScrollView {
                VStack(alignment: .leading, spacing: SymairaSpacing.xLarge) {
                    aboutSections
                    toolsSection
                    setupSection
                }
                .padding(16)
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Agents")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: About

    @ViewBuilder
    private var aboutSections: some View {
        SymairaNotice(
            message: "This screen is read-only. Manage profiles, harnesses and credentials in Symaira on your Mac.",
            tone: .informative
        )
        SymairaFormSection("State Cores") {
            SymairaFormRow("Vault", description: "Credentials and secrets, in their own process")
            SymairaFormDivider()
            SymairaFormRow("Memory", description: "Facts, rules and entities your agents keep")
            SymairaFormDivider()
            SymairaFormRow("Skills", description: "One skill library for every harness")
        }
        SymairaFormSection(
            "How It Works",
            footer: "A harness such as Claude Code or Codex connects to one MCP gateway instead of each tool separately."
        ) {
            Text("Agents in Symaira put the state cores behind one MCP gateway. Every harness connection gets its own profile, which decides exactly which tools that harness can see.")
                .symairaText(.body)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, SymairaSpacing.small)
        }
    }

    // MARK: Tools

    private var toolsSection: some View {
        SymairaFormSection(
            "Symaira Tools",
            footer: "MCP marks tools that an agent harness can call through a profile."
        ) {
            ForEach(Array(SymairaToolRegistry.active.enumerated()), id: \.element.id) { index, tool in
                if index > 0 { SymairaFormDivider() }
                SymairaFormRow(tool.displayName, description: tool.binaryName) {
                    if tool.supportsMCP {
                        SymairaBadge("MCP", tone: .informative)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: Setup

    private var setupSection: some View {
        SymairaFormSection(
            "Set Up on Your Mac",
            footer: "Run the commands in Terminal on the Mac where your agents work."
        ) {
            ForEach(steps) { step in
                if step.id > 1 { SymairaFormDivider() }
                stepRow(step)
            }
        }
    }

    private func stepRow(_ step: Step) -> some View {
        HStack(alignment: .top, spacing: SymairaSpacing.medium) {
            Text("\(step.id)")
                .font(SymairaTypography.readout)
                .foregroundStyle(SymairaTokens.ink3)
                .frame(minWidth: 24, alignment: .leading)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SymairaSpacing.xSmall) {
                Text(step.title).symairaText(.bodyEmphasized)
                if let command = step.command {
                    Text(verbatim: command)
                        .symairaText(.monoSmall)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let note = step.note {
                    Text(note).symairaText(.caption)
                }
            }
            Spacer(minLength: 0)
            if let command = step.command {
                CopyCommandButton(title: "Copy \(step.title) Command", command: command)
            }
        }
        .padding(.vertical, SymairaSpacing.small)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(step.id), \(step.title)")
    }
}

/// Icon button that copies one command. `SymairaIconButton` sizes its tap area
/// to the glyph (an outer `.frame` only adds empty space around it), so the
/// 44 pt target (A11Y-3) is set on the label and its content shape instead.
private struct CopyCommandButton: View {
    let title: String
    let command: String
    @State private var taps = 0

    var body: some View {
        Button {
            taps += 1
            UIPasteboard.general.string = command
        } label: {
            SymairaIconView(.copy, size: 18, trigger: taps)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(title)
    }
}
