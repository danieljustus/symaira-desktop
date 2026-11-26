import Foundation
import SymairaTheme

/// The areas of the window, one level above the destinations (navigation
/// draft section 2). Workspace is the document and knowledge work of Desktop;
/// Agents is the administration of agent access (Brain); Credentials is the
/// human-facing administration of the separate vault service. Settings is
/// never an area: it stays the native Settings window.
enum DeskArea: String, CaseIterable, Identifiable, Hashable {
    case workspace, agents, credentials

    var id: String { rawValue }

    /// Per-window selection, persisted with `@SceneStorage`.
    static let storageKey = "desk.area"

    var title: String {
        switch self {
        case .workspace: "Workspace"
        case .agents: "Agents"
        case .credentials: "Credentials"
        }
    }

    var icon: SymairaIcon {
        switch self {
        case .workspace: .productDesk
        case .agents: .productBrain
        case .credentials: .productVault
        }
    }
}

/// How the Agents area decides to show itself (`agents.areaMode`).
enum AgentsAreaMode: String, CaseIterable, Identifiable {
    /// Shown when a harness was detected on this Mac. The default.
    case automatic
    /// Always shown.
    case on
    /// Never shown, even when a harness is present.
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .on: "Always Show"
        case .off: "Hide"
        }
    }

    /// The stored mode; an absent or unknown value means automatic.
    static func stored(in defaults: UserDefaults = .standard) -> AgentsAreaMode {
        defaults.string(forKey: AgentsPreferenceKey.areaMode).flatMap(AgentsAreaMode.init(rawValue:))
            ?? .automatic
    }
}

/// Pure decisions about which areas exist and which one is shown.
enum AreaVisibility {
    /// Agents is visible when the user turned it on, or the mode is automatic
    /// and a harness was detected. Hysteresis: if
    /// detection flips to false while the user is inside Agents in this
    /// window, the area stays until they leave it, so the sidebar never
    /// removes the page under the pointer. `wasVisible` is what this window
    /// showed last, so a selection restored after a relaunch does not keep an
    /// area that was never shown. `off` is an explicit choice and always hides.
    static func agentsVisible(
        mode: AgentsAreaMode, detected: Bool, inside: Bool, wasVisible: Bool
    ) -> Bool {
        switch mode {
        case .on: return true
        case .off: return false
        case .automatic: return detected || (inside && wasVisible)
        }
    }

    /// Credentials follows the same rule; "detected" is the pinned file check
    /// for `symvault` (`CredentialsAreaState`), never a process launch.
    static func credentialsVisible(
        mode: CredentialsAreaMode, detected: Bool, inside: Bool, wasVisible: Bool
    ) -> Bool {
        switch mode {
        case .on: return true
        case .off: return false
        case .automatic: return detected || (inside && wasVisible)
        }
    }

    /// What decides the Settings ▸ Agents tab besides the mode and the area.
    struct SettingsTabEvidence: Equatable {
        /// `symbrain` was found (a probe ended with anything but "no binary").
        var symbrainFound = false
        /// A binary path is set in Settings.
        var overrideSet = false
        /// A harness was detected earlier in this session, including the
        /// cached answer the app started with.
        var harnessSeenInSession = false
    }

    /// The Settings ▸ Agents tab is where the mode, the CLI path and the
    /// unreachable page's "Open Settings" lead, so it is shown whenever one
    /// of them can matter: the area is visible, the mode is `on` or `off`
    /// (the tab that set it stays), `symbrain` is found, a path is set, or a
    /// harness was detected earlier in this session (so a window that kept the
    /// area through the hysteresis never loses the tab under "Check Again").
    /// Only automatic, no `symbrain`, no path and nothing seen keeps the tabs
    /// the app always had.
    static func agentsSettingsTabVisible(
        mode: AgentsAreaMode, areaVisible: Bool, evidence: SettingsTabEvidence = SettingsTabEvidence()
    ) -> Bool {
        areaVisible || mode != .automatic || evidence.symbrainFound || evidence.overrideSet
            || evidence.harnessSeenInSession
    }

    static func visibleAreas(agentsVisible: Bool, credentialsVisible: Bool = false) -> [DeskArea] {
        var areas: [DeskArea] = [.workspace]
        if agentsVisible { areas.append(.agents) }
        if credentialsVisible { areas.append(.credentials) }
        return areas
    }

    /// The switcher is drawn only when there is something to switch to; with
    /// one area the sidebar is the one the app always had.
    static func showsSwitcher(_ areas: [DeskArea]) -> Bool { areas.count > 1 }

    /// The area to show for a stored selection: a hidden, unknown or missing
    /// one falls back to the Workspace.
    static func effectiveArea(stored: String?, visible: [DeskArea]) -> DeskArea {
        guard let stored, let area = DeskArea(rawValue: stored), visible.contains(area) else {
            return .workspace
        }
        return area
    }

    /// Dropping a file starts an ingest, which is Workspace work only.
    static func acceptsFileDrop(in area: DeskArea) -> Bool { area == .workspace }
}

/// What the window body shows.
enum ShellContent: Equatable {
    case workspace
    case agents
    case credentials
    /// The Workspace needs a vault and there is none.
    case onboarding
    /// The Workspace needs the `symdesk` core and it is not ready.
    case coreUnavailable
}

/// The startup gate, relaxed for Agents and Credentials (decision D3): neither
/// waits for a document vault or for the `symdesk` core. The gate of the
/// Workspace is the one the app always had.
enum ShellGate {
    static func content(area: DeskArea, vaultConfigured: Bool, coreReady: Bool) -> ShellContent {
        switch area {
        case .agents: .agents
        case .credentials: .credentials
        case .workspace: !vaultConfigured ? .onboarding : (coreReady ? .workspace : .coreUnavailable)
        }
    }

    /// Whether the content sits inside the shared workspace shell. Onboarding
    /// and the core state are full-window screens, unless a visible area
    /// switcher needs the sidebar to stay reachable, so the user can leave
    /// them for Agents.
    static func usesSharedShell(_ content: ShellContent, switcherVisible: Bool) -> Bool {
        switch content {
        case .workspace, .agents, .credentials: true
        case .onboarding, .coreUnavailable: switcherVisible
        }
    }

    /// The app scene mounts the shell instead of the full-window onboarding
    /// when there is a vault, or when Agents or Credentials is visible and can
    /// be used without one.
    static func mountsShell(
        vaultConfigured: Bool, agentsVisible: Bool, credentialsVisible: Bool = false
    ) -> Bool {
        vaultConfigured || agentsVisible || credentialsVisible
    }
}

/// ⌘N is a Workspace action (it creates a note). From another area it first
/// switches to the Workspace; while the Workspace has no vault or core there is
/// nothing to create.
enum NewNoteRouting {
    enum Action: Equatable { case open, switchToWorkspaceThenOpen, ignore }

    static func action(area: DeskArea, workspaceReady: Bool) -> Action {
        guard workspaceReady else { return .ignore }
        return area == .workspace ? .open : .switchToWorkspaceThenOpen
    }
}

/// Everything the main window decides from the area state, in one value: which
/// areas exist, which one is shown, what the startup gate lets through, and
/// which Workspace-only behaviours (⌘1 to ⌘7, file drops, ⌘K, the editor menu
/// items) are live. `ContentView` renders from this and nothing else, so the
/// wiring can be tested without a window.
struct AreaShell: Equatable {
    let visibleAreas: [DeskArea]
    let area: DeskArea
    let gate: ShellContent
    /// A vault is configured and the `symdesk` core answers.
    let workspaceReady: Bool

    init(
        agentsVisible: Bool, credentialsVisible: Bool = false, storedArea: String?,
        vaultConfigured: Bool, coreReady: Bool
    ) {
        visibleAreas = AreaVisibility.visibleAreas(
            agentsVisible: agentsVisible, credentialsVisible: credentialsVisible)
        area = AreaVisibility.effectiveArea(stored: storedArea, visible: visibleAreas)
        gate = ShellGate.content(area: area, vaultConfigured: vaultConfigured, coreReady: coreReady)
        workspaceReady = vaultConfigured && coreReady
    }

    var showsSwitcher: Bool { AreaVisibility.showsSwitcher(visibleAreas) }
    var usesSharedShell: Bool { ShellGate.usesSharedShell(gate, switcherVisible: showsSwitcher) }
    /// ⌘1 to ⌘7 and the Navigate menu follow the selected area's list: the
    /// Workspace publishes its destinations, Agents its own, never both.
    var publishesDestinationCommands: Bool { AreaCommands.destinationCommandsAvailable(in: area) }
    var publishesAgentsDestinationCommands: Bool { area == .agents }
    var acceptsFileDrop: Bool { AreaVisibility.acceptsFileDrop(in: area) }
    /// ⌘K and the editor menu items act on the Workspace's model.
    var workspaceCommandsEnabled: Bool { AreaCommands.workspaceCommandsEnabled(selected: area) }
    var newNote: NewNoteRouting.Action { NewNoteRouting.action(area: area, workspaceReady: workspaceReady) }
}
