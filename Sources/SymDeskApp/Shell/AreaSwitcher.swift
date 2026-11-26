import SwiftUI
import SymairaTheme

/// The area switcher at the top of the sidebar (navigation draft 4.1): one
/// `SymairaNavigationButton` per visible area; the collapsed rail shows the
/// icons only. The button already carries the title as its accessibility
/// label and the selected trait.
struct AreaSwitcher: View {
    let areas: [DeskArea]
    @Binding var selection: DeskArea
    let showsLabels: Bool

    static func accessibilityIdentifier(for area: DeskArea) -> String {
        "symdesk-area-\(area.id)"
    }

    var body: some View {
        VStack(spacing: SymairaSpacing.xSmall) {
            ForEach(Array(areas.enumerated()), id: \.element) { index, area in
                SymairaNavigationButton(
                    area.title, icon: area.icon, isSelected: selection == area, showsLabel: showsLabels
                ) {
                    selection = area
                }
                .accessibilityIdentifier(Self.accessibilityIdentifier(for: area))
                .help("Show \(area.title) (⌥⌘\(index + 1))")
            }
        }
        .padding(3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Areas")
    }
}

/// A selection published as a focused value: the value to show and the way to
/// change it.
///
/// Focused values are compared on every evaluation of the view that publishes
/// them, and a changed one re-evaluates the whole `App` body (commands
/// included). A `Binding(get:set:)` or a closure is new on every evaluation, so
/// publishing one makes every evaluation look like a change and the scene
/// re-evaluates in a loop at 100 % CPU (`docs/one-app/screens.md`, "CPU spin").
/// This type compares by `selected` only; `select` must act through state or
/// reference types, never on a captured snapshot.
struct FocusedSelection<Value: Hashable>: Equatable {
    let selected: Value
    let select: (Value) -> Void

    var binding: Binding<Value> { Binding(get: { selected }, set: select) }

    static func == (lhs: FocusedSelection, rhs: FocusedSelection) -> Bool {
        lhs.selected == rhs.selected
    }
}

/// The front window's area selection, for `AreaCommands`. Compared by its
/// data (`FocusedSelection`).
struct AreaNavigation: Equatable {
    let visibleAreas: [DeskArea]
    let selected: DeskArea
    let select: (DeskArea) -> Void

    static func == (lhs: AreaNavigation, rhs: AreaNavigation) -> Bool {
        lhs.visibleAreas == rhs.visibleAreas && lhs.selected == rhs.selected
    }
}

private struct AreaNavigationKey: FocusedValueKey {
    typealias Value = AreaNavigation
}

extension FocusedValues {
    var areaNavigation: AreaNavigation? {
        get { self[AreaNavigationKey.self] }
        set { self[AreaNavigationKey.self] = newValue }
    }
}

private struct AgentsDestinationKey: FocusedValueKey {
    typealias Value = FocusedSelection<AgentsDestination>
}

extension FocusedValues {
    /// The Agents destination, published only while Agents is selected.
    var agentsDestination: FocusedSelection<AgentsDestination>? {
        get { self[AgentsDestinationKey.self] }
        set { self[AgentsDestinationKey.self] = newValue }
    }
}

/// What ⌘N does: the focused page's primary action (New Memory, Sync Skills, …)
/// when a page publishes one, otherwise New Note, which is Workspace work
/// (`NewNoteRouting` switches to the Workspace first).
enum NewItemRouting {
    struct Resolved: Equatable {
        let title: String
        /// True: run the page's action. False: create a note.
        let usesPage: Bool
        let isEnabled: Bool
    }

    static let fallbackTitle = "New Note"

    static func resolve(pageTitle: String?, pageEnabled: Bool) -> Resolved {
        guard let pageTitle else { return Resolved(title: fallbackTitle, usesPage: false, isEnabled: true) }
        return Resolved(title: pageTitle, usesPage: true, isEnabled: pageEnabled)
    }
}

/// The command group of the area shell: View ▸ Show Workspace (⌥⌘1), Show
/// Agents (⌥⌘2, only while the area is visible) and Refresh (⌘R, the page in
/// front). Digits ⌘1 to ⌘7 stay with `SymairaCommands`, which the selected
/// area feeds with its destinations.
struct AreaCommands: Commands {
    @FocusedValue(\.areaNavigation) private var navigation
    @FocusedValue(\.refreshAction) private var refresh

    struct Entry: Equatable {
        let area: DeskArea
        let title: String
        let digit: Character
    }

    static func entries(visibleAreas: [DeskArea]) -> [Entry] {
        visibleAreas.enumerated().map { index, area in
            Entry(area: area, title: "Show \(area.title)", digit: Character("\(index + 1)"))
        }
    }

    /// ⌘1 to ⌘7 act on the selected area's destination list; only the
    /// Workspace has one today.
    nonisolated static func destinationCommandsAvailable(in area: DeskArea) -> Bool { area == .workspace }

    /// ⌘K and the View menu's editor items (preview, inspector, AI dock) act
    /// on the Workspace's model, which is hidden while another area is shown.
    /// `selected` is nil when no window is focused, where they stay as they
    /// were.
    nonisolated static func workspaceCommandsEnabled(selected: DeskArea?) -> Bool {
        selected == .workspace || selected == nil
    }

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            if let navigation, AreaVisibility.showsSwitcher(navigation.visibleAreas) {
                Divider()
                ForEach(Self.entries(visibleAreas: navigation.visibleAreas), id: \.area) { entry in
                    Button(entry.title) { navigation.select(entry.area) }
                        .keyboardShortcut(KeyEquivalent(entry.digit), modifiers: [.command, .option])
                }
                Divider()
                Button("Refresh") { refresh?.perform() }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(refresh == nil)
            }
        }
    }
}

/// What the main window shows instead of the full-window onboarding: the
/// shell (`shell`) when there is a vault, or when Agents or Credentials is
/// visible and can be used without one (`ShellGate.mountsShell`). Both areas'
/// hysteresis uses this window's selection and what it showed last, so the
/// page under the pointer does not disappear when detection flips.
struct MainWindowMount<Shell: View, Fallback: View>: View {
    let vaultConfigured: Bool
    @ViewBuilder let shell: () -> Shell
    @ViewBuilder let fallback: () -> Fallback

    @ObservedObject private var agents: AgentsAreaState
    @ObservedObject private var credentials: CredentialsAreaState
    @SceneStorage(DeskArea.storageKey) private var storedArea = DeskArea.workspace.rawValue
    @State private var agentsWasVisible = false
    @State private var credentialsWasVisible = false

    /// `agents` and `credentials` are the live states of the app; tests pass
    /// their own.
    init(
        vaultConfigured: Bool, agents: AgentsAreaState = .shared,
        credentials: CredentialsAreaState = .shared,
        @ViewBuilder shell: @escaping () -> Shell, @ViewBuilder fallback: @escaping () -> Fallback
    ) {
        self.vaultConfigured = vaultConfigured
        self.shell = shell
        self.fallback = fallback
        _agents = ObservedObject(wrappedValue: agents)
        _credentials = ObservedObject(wrappedValue: credentials)
    }

    private var agentsVisible: Bool {
        agents.isVisible(inside: storedArea == DeskArea.agents.rawValue, wasVisible: agentsWasVisible)
    }

    private var credentialsVisible: Bool {
        credentials.isVisible(
            inside: storedArea == DeskArea.credentials.rawValue, wasVisible: credentialsWasVisible)
    }

    var body: some View {
        Group {
            if ShellGate.mountsShell(
                vaultConfigured: vaultConfigured, agentsVisible: agentsVisible,
                credentialsVisible: credentialsVisible)
            {
                shell()
            } else {
                fallback()
            }
        }
        .onChange(of: agentsVisible, initial: true) { _, visible in agentsWasVisible = visible }
        .onChange(of: credentialsVisible, initial: true) { _, visible in credentialsWasVisible = visible }
    }
}
