import SymBrainCore
import SymairaCLIRunner
import SymairaTheme
import XCTest

@testable import SymDesk

/// The area shell (module plan A2.2): what the sidebar shows, how the startup
/// gate is relaxed for Agents, commands and Settings. Pure decisions are
/// tested as tables; nothing here launches the app or touches user settings.
@MainActor
final class AreaShellTests: XCTestCase {
    private var suites: [String] = []
    private var temporaryFolders: [URL] = []

    override func tearDown() {
        for name in suites { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        for folder in temporaryFolders { try? FileManager.default.removeItem(at: folder) }
        suites = []
        temporaryFolders = []
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let name = "area-shell-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    // MARK: - Sidebar snapshot: nothing changes with automatic and no symbrain

    /// Destination ids, titles and the ⌘1 to ⌘7 entries are exactly what the
    /// app shipped before the area shell. Changing any of them is a decision,
    /// not a side effect of this package.
    func testWorkspaceDestinationsAreUnchanged() {
        XCTAssertEqual(
            DeskDestination.allCases.map(\.id),
            ["overview", "notes", "library", "inbox", "meetings", "knowledge", "safetyNet"])
        XCTAssertEqual(
            DeskDestination.allCases.map(\.title),
            ["Dashboard", "Notes", "Library", "Inbox", "Meetings", "Knowledge", "Safety Net"])
        XCTAssertEqual(
            DeskDestination.commandEntries.map(\.label),
            ["Dashboard", "Notes", "Library", "Inbox", "Meetings", "Knowledge", "Safety Net"])
        XCTAssertEqual(
            DeskDestination.commandEntries.map(\.value.id), DeskDestination.allCases.map(\.id))
    }

    func testAutomaticWithoutSymbrainLeavesTheSidebarAsItWas() async {
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults)
        await probe.refresh { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }.value
        let visible = AreaVisibility.agentsVisible(
            mode: AgentsAreaMode.stored(in: defaults), detected: probe.detected,
            inside: false, wasVisible: false)
        let areas = AreaVisibility.visibleAreas(agentsVisible: visible)
        XCTAssertEqual(areas, [.workspace])
        XCTAssertFalse(AreaVisibility.showsSwitcher(areas), "no switcher is drawn")
        // With the switcher hidden the gate is today's gate: the shared shell
        // only hosts a ready workspace; onboarding and the core state stay full window.
        for (content, shared) in [
            (ShellContent.workspace, true), (.onboarding, false), (.coreUnavailable, false),
        ] {
            XCTAssertEqual(
                ShellGate.usesSharedShell(content, switcherVisible: AreaVisibility.showsSwitcher(areas)),
                shared, "\(content)")
        }
        XCTAssertEqual(
            AreaCommands.entries(visibleAreas: areas).map(\.title), ["Show Workspace"])
    }

    // MARK: - Areas

    func testAreasAndTheirLabels() {
        XCTAssertEqual(DeskArea.allCases.map(\.rawValue), ["workspace", "agents", "credentials"])
        XCTAssertEqual(DeskArea.allCases.map(\.title), ["Workspace", "Agents", "Credentials"])
        XCTAssertEqual(DeskArea.allCases.map(\.icon), [.productDesk, .productBrain, .productVault])
        XCTAssertEqual(DeskArea.storageKey, "desk.area")
    }

    func testVisibleAreasAndTheEffectiveSelection() {
        XCTAssertEqual(AreaVisibility.visibleAreas(agentsVisible: true), [.workspace, .agents])
        XCTAssertTrue(AreaVisibility.showsSwitcher([.workspace, .agents]))
        let both: [DeskArea] = [.workspace, .agents]
        XCTAssertEqual(AreaVisibility.effectiveArea(stored: "agents", visible: both), .agents)
        // A restored selection of a hidden area, an unknown value and nil fall back.
        XCTAssertEqual(AreaVisibility.effectiveArea(stored: "agents", visible: [.workspace]), .workspace)
        XCTAssertEqual(AreaVisibility.effectiveArea(stored: "vault", visible: both), .workspace)
        XCTAssertEqual(AreaVisibility.effectiveArea(stored: nil, visible: both), .workspace)
    }

    // MARK: - Startup gate (decision D3)

    func testGateTable() {
        struct Row {
            let area: DeskArea
            let vault: Bool
            let core: Bool
            let content: ShellContent
        }
        let table = [
            Row(area: .workspace, vault: true, core: true, content: .workspace),
            Row(area: .workspace, vault: true, core: false, content: .coreUnavailable),
            Row(area: .workspace, vault: false, core: true, content: .onboarding),
            Row(area: .workspace, vault: false, core: false, content: .onboarding),
            // Agents never waits for the vault or the symdesk core.
            Row(area: .agents, vault: true, core: true, content: .agents),
            Row(area: .agents, vault: true, core: false, content: .agents),
            Row(area: .agents, vault: false, core: true, content: .agents),
            Row(area: .agents, vault: false, core: false, content: .agents),
        ]
        for row in table {
            XCTAssertEqual(
                ShellGate.content(area: row.area, vaultConfigured: row.vault, coreReady: row.core),
                row.content, "\(row)")
        }
    }

    func testAVisibleSwitcherKeepsTheShellUpInEveryState() {
        for content in [ShellContent.workspace, .agents, .onboarding, .coreUnavailable] {
            XCTAssertTrue(ShellGate.usesSharedShell(content, switcherVisible: true), "\(content)")
        }
        XCTAssertTrue(ShellGate.usesSharedShell(.agents, switcherVisible: false))
    }

    /// With Agents visible and no vault the app mounts the shell instead of
    /// the full-window onboarding; with Agents hidden it does what it did.
    func testStandaloneShellOnlyWhenAgentsIsVisible() {
        XCTAssertTrue(ShellGate.mountsShell(vaultConfigured: true, agentsVisible: false))
        XCTAssertTrue(ShellGate.mountsShell(vaultConfigured: false, agentsVisible: true))
        XCTAssertFalse(ShellGate.mountsShell(vaultConfigured: false, agentsVisible: false))
    }

    // MARK: - Commands

    func testAreaCommandEntries() {
        let both = AreaCommands.entries(visibleAreas: [.workspace, .agents])
        XCTAssertEqual(both.map(\.title), ["Show Workspace", "Show Agents"])
        XCTAssertEqual(both.map(\.digit), ["1", "2"])
        XCTAssertEqual(both.map(\.area), [.workspace, .agents])
        XCTAssertEqual(AreaCommands.entries(visibleAreas: [.workspace]).map(\.area), [.workspace])
    }

    /// ⌘1 to ⌘7 follow the selected area: the destination list is the
    /// Workspace's, so only the Workspace publishes it.
    func testDestinationShortcutsFollowTheArea() {
        XCTAssertTrue(AreaCommands.destinationCommandsAvailable(in: .workspace))
        XCTAssertFalse(AreaCommands.destinationCommandsAvailable(in: .agents))
    }

    func testNewNoteIsAWorkspaceAction() {
        XCTAssertEqual(NewNoteRouting.action(area: .workspace, workspaceReady: true), .open)
        XCTAssertEqual(
            NewNoteRouting.action(area: .agents, workspaceReady: true), .switchToWorkspaceThenOpen)
        XCTAssertEqual(NewNoteRouting.action(area: .workspace, workspaceReady: false), .ignore)
        XCTAssertEqual(NewNoteRouting.action(area: .agents, workspaceReady: false), .ignore)
    }

    func testFileDropBelongsToTheWorkspace() {
        XCTAssertTrue(AreaVisibility.acceptsFileDrop(in: .workspace))
        XCTAssertFalse(AreaVisibility.acceptsFileDrop(in: .agents))
    }

    // MARK: - Settings

    func testTheAgentsSettingsTabIsSecondAndPersistsItsOwnValue() {
        XCTAssertEqual(
            DeskSettingsTab.allCases.map(\.rawValue),
            ["general", "agents", "rules", "searchIndex", "companionTools"])
        XCTAssertEqual(
            DeskSettingsTab.available(agentsAvailable: true).map(\.rawValue),
            ["general", "agents", "rules", "searchIndex", "companionTools"])
        XCTAssertEqual(DeskSettingsTab.agents.title, "Agents")
        XCTAssertEqual(DeskSettingsTab.agents.icon, .productBrain)
        // The keys of the shell are the ones the navigation draft names.
        XCTAssertEqual(AgentsPreferenceKey.areaMode, "agents.areaMode")
        XCTAssertEqual(AgentsPreferenceKey.detected, "agents.detected")
        XCTAssertEqual(AgentsPreferenceKey.detectedAt, "agents.detectedAt")
        XCTAssertEqual(AgentsPreferenceKey.binaryPathOverride, "brain.binaryPathOverride")
    }

    /// Automatic with no harness (no `symbrain`): Settings has the tabs the app
    /// had before the area shell. With the area, the Agents tab joins.
    func testWithoutTheAreaTheSettingsTabsAreTheOnesTheAppAlwaysHad() {
        let shipped = ["general", "rules", "searchIndex", "companionTools"]
        XCTAssertEqual(DeskSettingsTab.available(agentsAvailable: false).map(\.rawValue), shipped)
        // A stored Agents selection falls back to General when the tab is absent.
        let tabs = DeskSettingsTab.available(agentsAvailable: false)
        XCTAssertEqual(DeskSettingsTab.agents.resolved(in: tabs), .general)
        XCTAssertEqual(DeskSettingsTab.rules.resolved(in: tabs), .rules)
        XCTAssertEqual(DeskSettingsTab.agents.resolved(in: DeskSettingsTab.available(agentsAvailable: true)), .agents)
    }

    private func makeState(
        defaults: UserDefaults
    ) -> (AgentsAreaState, AgentsProbe, BrainConnection) {
        let probe = AgentsProbe(defaults: defaults)
        let connection = BrainConnection(
            defaults: defaults, probe: probe, clientFactory: { _ in BrainConnection.makeClient(overridePath: "") })
        return (AgentsAreaState(connection: connection, defaults: defaults), probe, connection)
    }

    /// The live state decides the tab: nothing found hides it, a found harness
    /// shows it, and the tab stays once the area was shown, even when the
    /// next check finds nothing (A2.3 review I1).
    func testTheSettingsTabFollowsTheLiveAreaState() async {
        let defaults = makeDefaults()
        let (state, probe, _) = makeState(defaults: defaults)
        XCTAssertFalse(state.showsSettingsTab)
        await probe.refresh { [AgentsProbe.Harness(name: "Claude Code", configFound: true)] }.value
        XCTAssertTrue(state.showsSettingsTab)
        await probe.refresh { [] }.value
        XCTAssertFalse(state.isVisible(), "the area itself is gone for a new window")
        XCTAssertTrue(state.showsSettingsTab, "a harness was seen in this session")
        defaults.set("off", forKey: AgentsPreferenceKey.areaMode)
        XCTAssertTrue(state.showsSettingsTab)
        defaults.set("on", forKey: AgentsPreferenceKey.areaMode)
        XCTAssertTrue(state.showsSettingsTab)
    }

    /// The hysteresis flip: the Agents area is open, `symbrain` stops working,
    /// the user presses Check Again, detection flips to false. "Open Settings"
    /// of the unreachable page must still land on the Agents tab.
    func testOpenSettingsFromTheUnreachablePageAlwaysFindsTheAgentsTab() async {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AgentsPreferenceKey.detected)  // the cached answer of an earlier run
        let (state, probe, _) = makeState(defaults: defaults)
        XCTAssertTrue(state.isVisible())
        // Check Again: the binary is gone now.
        await probe.refresh { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }.value
        XCTAssertFalse(probe.detected)
        XCTAssertTrue(state.isVisible(inside: true, wasVisible: true), "the window keeps the area")
        XCTAssertFalse(state.isVisible(), "a new window would not show it")
        let tabs = DeskSettingsTab.available(agentsAvailable: state.showsSettingsTab)
        XCTAssertTrue(tabs.contains(.agents))
        XCTAssertEqual(DeskSettingsTab.agents.resolved(in: tabs), .agents)
    }

    /// M8: with `symbrain` installed and no harness config the area stays
    /// hidden, but the tab is there so the user can opt in; with no `symbrain`
    /// and no path it is not.
    func testTheTabAppearsWhenSymbrainIsFoundOrAPathIsSetAndNotOtherwise() async {
        let defaults = makeDefaults()
        let (state, probe, connection) = makeState(defaults: defaults)
        await probe.refresh { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }.value
        XCTAssertFalse(state.showsSettingsTab, "automatic, no symbrain, no path: today's tabs")
        await probe.refresh { [] }.value
        XCTAssertFalse(state.isVisible())
        XCTAssertTrue(state.showsSettingsTab, "symbrain answered: the user can opt in")

        let other = makeDefaults()
        let (state2, probe2, connection2) = makeState(defaults: other)
        await probe2.refresh { throw CLIRunnerError.binaryNotFound(tool: "symbrain") }.value
        XCTAssertFalse(state2.showsSettingsTab)
        connection2.apply(binaryPath: "/usr/bin/false")
        XCTAssertTrue(state2.showsSettingsTab, "a path is set")
        connection2.apply(binaryPath: "")
        withExtendedLifetime(connection) {}
    }

    // MARK: - Commands that act on the Workspace

    func testWorkspaceCommandsAreOffWhileAgentsIsSelected() {
        XCTAssertTrue(AreaCommands.workspaceCommandsEnabled(selected: .workspace))
        XCTAssertFalse(AreaCommands.workspaceCommandsEnabled(selected: .agents))
        XCTAssertTrue(AreaCommands.workspaceCommandsEnabled(selected: nil), "no focused window: as before")
    }

    // MARK: - Wiring: the decisions ContentView renders from

    /// `ContentView` renders from `AreaShell`, which `AgentsAreaState` fills.
    /// This runs the real state with a real connection and a stub probe.
    func testTheWindowDecisionsFollowTheLiveAreaState() async {
        let defaults = makeDefaults()
        let probe = AgentsProbe(defaults: defaults)
        let connection = BrainConnection(
            defaults: defaults, probe: probe, clientFactory: { _ in BrainConnection.makeClient(overridePath: "") })
        let state = AgentsAreaState(connection: connection, defaults: defaults)

        // Nothing detected: one area, today's window.
        var shell = state.shell(storedArea: "agents", wasVisible: false, vaultConfigured: true, coreReady: true)
        XCTAssertEqual(shell.visibleAreas, [.workspace])
        XCTAssertEqual(shell.area, .workspace, "a stored Agents selection falls back")
        XCTAssertFalse(shell.showsSwitcher)
        XCTAssertEqual(shell.gate, .workspace)
        XCTAssertTrue(shell.publishesDestinationCommands)
        XCTAssertTrue(shell.acceptsFileDrop)
        XCTAssertTrue(shell.workspaceCommandsEnabled)

        // A harness is found: the area appears and the selection holds.
        await probe.refresh { [AgentsProbe.Harness(name: "Claude Code", configFound: true)] }.value
        shell = state.shell(storedArea: "agents", wasVisible: false, vaultConfigured: false, coreReady: false)
        XCTAssertEqual(shell.visibleAreas, [.workspace, .agents])
        XCTAssertEqual(shell.area, .agents)
        XCTAssertEqual(shell.gate, .agents, "Agents never waits for a vault or the core")
        XCTAssertTrue(shell.usesSharedShell)
        XCTAssertFalse(shell.publishesDestinationCommands, "⌘1 to ⌘7 are Workspace only")
        XCTAssertFalse(shell.acceptsFileDrop)
        XCTAssertFalse(shell.workspaceCommandsEnabled, "⌘K and the editor items are off")
        XCTAssertEqual(shell.newNote, .ignore, "no vault: nothing to create")

        // With a ready workspace, ⌘N from Agents switches first.
        shell = state.shell(storedArea: "agents", wasVisible: true, vaultConfigured: true, coreReady: true)
        XCTAssertEqual(shell.newNote, .switchToWorkspaceThenOpen)

        // Detection flips to false while inside Agents: hysteresis keeps it.
        await probe.refresh { [] }.value
        shell = state.shell(storedArea: "agents", wasVisible: true, vaultConfigured: true, coreReady: true)
        XCTAssertEqual(shell.area, .agents)
        // The user left (the Workspace is selected): it goes.
        shell = state.shell(storedArea: "workspace", wasVisible: true, vaultConfigured: true, coreReady: true)
        XCTAssertEqual(shell.visibleAreas, [.workspace])

        // The user switched it off: hidden even when detected.
        await probe.refresh { [AgentsProbe.Harness(name: "Cursor", configFound: true)] }.value
        defaults.set("off", forKey: AgentsPreferenceKey.areaMode)
        shell = state.shell(storedArea: "agents", wasVisible: true, vaultConfigured: true, coreReady: true)
        XCTAssertEqual(shell.visibleAreas, [.workspace])
    }

    func testAgentsDestinationCommandsFollowTheSelectedArea() {
        let workspace = AreaShell(agentsVisible: true, storedArea: "workspace", vaultConfigured: true, coreReady: true)
        XCTAssertTrue(workspace.publishesDestinationCommands)
        XCTAssertFalse(workspace.publishesAgentsDestinationCommands)
        let agents = AreaShell(agentsVisible: true, storedArea: "agents", vaultConfigured: true, coreReady: true)
        XCTAssertFalse(agents.publishesDestinationCommands)
        XCTAssertTrue(agents.publishesAgentsDestinationCommands)
    }

    /// ⌘N: a page's primary action while one is in front, otherwise New Note.
    func testNewItemRoutingPrefersThePagesPrimaryAction() {
        XCTAssertEqual(
            NewItemRouting.resolve(pageTitle: nil, pageEnabled: true),
            .init(title: "New Note", usesPage: false, isEnabled: true))
        XCTAssertEqual(
            NewItemRouting.resolve(pageTitle: "New Memory", pageEnabled: true),
            .init(title: "New Memory", usesPage: true, isEnabled: true))
        XCTAssertEqual(
            NewItemRouting.resolve(pageTitle: "New Memory", pageEnabled: false),
            .init(title: "New Memory", usesPage: true, isEnabled: false),
            "a disabled page action never falls back to creating a note")
    }

    // MARK: - Accessibility labels of the area buttons

    /// `SymairaNavigationButton` takes its accessibility label from the title
    /// it is given (CoreKit), so the label of each area button is the area's
    /// title; the identifier is what UI automation addresses. Rendering the
    /// switcher needs the SymairaTheme resource bundle, which only exists
    /// inside the host app, so the rendered tree is a running-build check
    /// (not run in this package).
    func testEveryAreaButtonHasALabelAndAnIdentifier() {
        XCTAssertEqual(AreaSwitcher.accessibilityIdentifier(for: .workspace), "symdesk-area-workspace")
        XCTAssertEqual(AreaSwitcher.accessibilityIdentifier(for: .agents), "symdesk-area-agents")
        XCTAssertEqual(AreaSwitcher.accessibilityIdentifier(for: .credentials), "symdesk-area-credentials")
        let labels = DeskArea.allCases.map(\.title)
        XCTAssertEqual(labels, ["Workspace", "Agents", "Credentials"])
        XCTAssertEqual(Set(labels).count, labels.count, "labels distinguish the buttons")
        for area in DeskArea.allCases {
            XCTAssertFalse(area.title.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}
