import SwiftUI
import SymairaTheme
import SymBrainCore
import SymDeskCore

struct SymDeskApp: App {
    @StateObject private var core = DeskCore.shared
    @StateObject private var watcher = EventWatcher.shared
    @StateObject private var notificationManager = NotificationManager.shared
    /// Startup recovery of an interrupted credential copy. Owned by the app so
    /// it survives every window rebuild, like the Brain app's copy recovery.
    @StateObject private var copyRecovery = VaultCopyRecovery.application
    /// App-scope recorder: created with the app, outside any view or `.task`,
    /// so a capture keeps running after every window is closed. Deliberately
    /// not observed here: it republishes every second while recording, which
    /// would re-evaluate this whole scene. The scene observes `activity`.
    private let recorder = RecordingHost.shared.recorder
    private let processor = RecordingHost.shared.processor
    @StateObject private var activity = RecordingActivity(recorder: RecordingHost.shared.recorder)
    @NSApplicationDelegateAdaptor(AppLifecycleDelegate.self) private var appDelegate
    @AppStorage(MeetPreferenceKey.menuBarEnabled) private var menuBarEnabled = false
    /// Mirrors the dictation switch so the menu bar item follows it. Only read here;
    /// the switch itself lives in Settings.
    @AppStorage(DictationPreferenceKey.enabled) private var dictationEnabled = false

    /// Set when a vault is configured but its folder is gone, so onboarding can
    /// name the path instead of opening it as an empty vault (issue #444).
    @State private var missingVaultPath = VaultConfig.missingLocalVaultPath
    @State private var vaultConfigured = VaultConfig.hasConfiguredVault
        && VaultConfig.missingLocalVaultPath == nil
    @State private var showDemoBanner = VaultConfig.isDemoMode
    @AppStorage(DeskPreferenceKey.appearance) private var appearance: SymairaAppearance = .system
    @FocusedValue(\.deskDestination) private var destination
    @FocusedValue(\.areaNavigation) private var areaNavigation
    @FocusedValue(\.agentsDestination) private var agentsDestination
    @FocusedValue(\.primaryAction) private var primaryAction
    /// Bumped when the vault is reset, so a window kept up for Agents starts
    /// the next vault with a fresh `ContentView` and model.
    @State private var vaultEpoch = 0

    private var menuBarInserted: Binding<Bool> {
        Binding(
            get: {
                LifecyclePolicy.menuBarItemInserted(
                    recordingActive: activity.isActive, menuBarEnabled: menuBarEnabled,
                    dictationEnabled: dictationEnabled)
            },
            set: { inserted in
                // SwiftUI may call this with `false` when it reconciles an item that is
                // not inserted, not only when the user ⌘-drags it away. Write only a
                // real change, and never while a capture or dictation keeps the item.
                if let next = LifecyclePolicy.menuBarSettingWrite(
                    inserted: inserted, recordingActive: activity.isActive,
                    dictationEnabled: dictationEnabled, current: menuBarEnabled)
                {
                    menuBarEnabled = next
                }
            }
        )
    }

    /// ⌘K and the editor items of the View menu act on the Workspace, so they
    /// are off while the Agents area is the selected one in the focused window.
    private var workspaceCommandsEnabled: Bool {
        AreaCommands.workspaceCommandsEnabled(selected: areaNavigation?.selected)
    }

    init() {
        // Dictation is created and, if the user switched it on earlier and macOS already
        // grants what it needs, re-armed here, at app level and not from a view, so it keeps
        // working with every window closed. It never prompts for a permission at launch.
        MainActor.assumeIsolated {
            VaultPromptLifetime.installApplicationTerminationObserver()
            DictationHost.shared.resumeIfEnabled()
            AgentsAreaState.shared.start()
            // File-only check for the pinned vault service; no process is run.
            CredentialsAreaState.shared.refresh()
            // Only when the user switched "Check on Launch" on (default off);
            // it never installs anything.
            Task { await DeskUpdateModel.shared.checkOnLaunchIfEnabled() }
        }
    }

    var body: some Scene {
        WindowGroup(id: DeskWindowID.main) {
            Group {
                MainWindowMount(vaultConfigured: vaultConfigured) {
                    ContentView(vaultConfigured: vaultConfigured, missingVaultPath: missingVaultPath)
                        .id(vaultEpoch)
                        .overlay(alignment: .top) {
                            VStack(spacing: 0) {
                                if showDemoBanner {
                                    DemoBanner()
                                }
                                BrainMigrationNoticeBanner()
                                FirstLaunchNoticeBanner()
                                AppIdentityNoticeBanner()
                            }
                        }
                } fallback: {
                    OnboardingView(missingVaultPath: missingVaultPath)
                }
            }
            .environmentObject(core)
            .environmentObject(watcher)
            .environmentObject(notificationManager)
            .environmentObject(recorder)
            .environmentObject(processor)
            .registersAsMainWindow()
            .onAppear { appearance.apply() }
            .onChange(of: appearance) { _, value in value.apply() }
            // The Brain app entry owned this warning; Desktop is now the only
            // consumer. It queries only its own receipt, never the clipboard.
            .task { await copyRecovery.recoverOnLaunch(using: VaultValueClient()) }
            .safeAreaInset(edge: .top) {
                if copyRecovery.hasUnconfirmedCopy {
                    SymairaNotice(
                        title: "Clipboard May Still Hold a Copied Value",
                        message: "Symaira Vault did not confirm the last copy. Copy non-sensitive text to replace the clipboard contents if needed.",
                        tone: .warning
                    ) { copyRecovery.dismissUnconfirmedCopyNotice() }
                    .padding(SymairaSpacing.medium)
                }
            }
            .task {
                await core.initialize()
                // Skipped when the configured folder is gone: loading it would
                // point every command at a path that no longer exists (#444).
                if vaultConfigured {
                    core.loadVaultFromConfig()
                    VaultConfig.reconcileFinderFavoritesOnLaunch()
                }
                if let tool = core.tool, vaultConfigured {
                    watcher.start(tool: tool, vaultPath: core.vaultPath)
                }
                // Awaits the authorization before the first badge refresh (re-review R-1).
                await notificationManager.launch(source: core)
            }
            .onReceive(NotificationCenter.default.publisher(for: .onboardingComplete)) { _ in
                missingVaultPath = nil
                vaultConfigured = true
                showDemoBanner = VaultConfig.isDemoMode
                core.loadVaultFromConfig()
                if let tool = core.tool {
                    watcher.start(tool: tool, vaultPath: core.vaultPath)
                }
                Task {
                    await notificationManager.refreshNotifications(with: core)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .vaultSwitched)) { _ in
                // A different vault became active: tear down the event watcher
                // and restart it against the new path so no events leak across
                // vaults (issue #296).
                watcher.reset()
                showDemoBanner = VaultConfig.isDemoMode
                if let tool = core.tool {
                    watcher.start(tool: tool, vaultPath: core.vaultPath)
                }
                Task {
                    await notificationManager.refreshNotifications(with: core)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .vaultReset)) { _ in
                missingVaultPath = nil
                vaultConfigured = false
                showDemoBanner = false
                vaultEpoch += 1
            }
        }
        .symairaWorkspaceWindow()
        .defaultSize(width: 1280, height: 820)
        .commands {
            // Navigate menu: ⌘1 to ⌘7 for the sidebar destinations (SHELL-9).
            if let destination {
                SymairaCommands(destinations: DeskDestination.commandEntries, selection: destination.binding)
            }
            // ⌘1 to ⌘6 while Agents is selected (the Workspace publishes its own list).
            if let agentsDestination {
                SymairaCommands(destinations: AgentsDestination.commandEntries, selection: agentsDestination.binding)
            }
            AreaCommands()
            // No custom app-settings entry: the `Settings` scene below already
            // contributes the standard "Settings…" item on Cmd+,. Declaring
            // both put two settings entries in the app menu (issue #446). The
            // in-app Rules screen stays reachable from the sidebar, and
            // `openRulesSettings` is still posted from the AI chat panel.
            //
            // These belong in the standard File and View menus. `CommandMenu`
            // always creates a *new* top-level menu, which left the menu bar
            // with two File menus and two View menus, and Cmd+N / Cmd+W each
            // bound twice (issue #442). `CommandGroup` merges instead.
            //
            // New Note replaces New Window rather than sitting beside it: this
            // is a single-vault workspace, so Cmd+N belongs to the note, and
            // replacing the slot removes the duplicate binding outright. A page
            // of the Agents area that publishes a primary action takes Cmd+N
            // while it is in front (`NewItemRouting`).
            CommandGroup(replacing: .newItem) {
                let newItem = NewItemRouting.resolve(
                    pageTitle: primaryAction?.title, pageEnabled: primaryAction?.isEnabled ?? true)
                Button(newItem.title) {
                    if newItem.usesPage {
                        primaryAction?.perform()
                    } else {
                        NotificationCenter.default.post(name: .openNewNoteSheet, object: nil)
                    }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!newItem.isEnabled)
                Button("New Daily Note") {
                    Task { _ = try? await core.noteDaily() }
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button("Reveal Vault in Finder") {
                    if let path = core.vaultPath {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                    }
                }
                .disabled(core.vaultPath == nil)
            }
            // No custom Close: the standard File menu already provides one on
            // Cmd+W, and duplicating it was the second half of #442.
            CommandGroup(after: .sidebar) {
                Button("Command Palette") {
                    NotificationCenter.default.post(name: .openCommandPalette, object: nil)
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(!workspaceCommandsEnabled)
            }
            // View-menu commands for the editor surfaces so preview,
            // inspector and AI dock stay reachable when the toolbar is
            // crowded or hidden (issue #651). The notifications are handled
            // by ContentView below the toolbar declarations.
            CommandGroup(after: .sidebar) {
                Divider()
                Button("Toggle Markdown Preview") {
                    NotificationCenter.default.post(name: .toggleEditorPreview, object: nil)
                }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(!workspaceCommandsEnabled)
                Button("Toggle Properties Inspector") {
                    NotificationCenter.default.post(name: .toggleEditorInspector, object: nil)
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(!workspaceCommandsEnabled)
                Button("Open AI Dock") {
                    NotificationCenter.default.post(name: .openEditorAIDock, object: nil)
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(!workspaceCommandsEnabled)
            }
        }

        // Recording and dictation controls: present while a capture is active or
        // paused, while dictation is enabled, or while the user setting is on. The
        // app keeps running after its last window closes exactly while this item is
        // present (AppLifecycleDelegate).
        MenuBarExtra(isInserted: menuBarInserted) {
            MeetingRecordingMenu(recorder: recorder, processor: processor)
        } label: {
            MeetingMenuBarLabel(recorder: recorder)
        }
        .menuBarExtraStyle(.window)

        SymairaSettingsScene {
            DeskSettingsHost()
                .environmentObject(core)
                .environmentObject(watcher)
                .onAppear { appearance.apply() }
        }
    }
}

/// Demo-mode notice with the way out (STATE-5 style inline notice instead
/// of a champagne bar, NN-3).
private struct DemoBanner: View {
    @EnvironmentObject var core: DeskCore

    var body: some View {
        HStack(spacing: SymairaSpacing.medium) {
            SymairaStatusLabel("Demo Mode", tone: .informative)
            Spacer(minLength: SymairaSpacing.small)
            Button("Leave Demo Mode") {
                VaultConfig.reset()
                core.vaultPath = nil
                NotificationCenter.default.post(name: .vaultReset, object: nil)
            }
            .symairaButtonStyle(.secondary)
        }
        .padding(.horizontal, SymairaSpacing.medium)
        .padding(.vertical, SymairaSpacing.small)
        .symairaCard(padding: 0)
        .padding(.horizontal, SymairaSpacing.xLarge)
        .padding(.top, SymairaSpacing.small)
        .frame(maxWidth: 720)
    }
}
