# One app: screen cards for the area shell (package A2.2)

Cards in the six-line form of `symaira-corekit/swift/GUIDELINES.md` section 2 (pin `0.23.0`),
written before the code. They refine `navigation.md` sections 2, 3, 4.1 and 4.9 for what A2.2
ships: the shell, not the Brain pages. The Agents area has **no pages yet** (A2.3 brings them).

## 1. Sidebar with the area switcher (changed: `ContentSidebarView`, new `AreaSwitcher`)

1. **Destination:** the shell. The switcher sits at the top of the sidebar and has two entries,
   Workspace and Agents (Credentials comes in A4). It is drawn only when more than one area is
   visible; with one visible area the sidebar is today's sidebar, unchanged (ids `symdesk-nav-*`,
   ⌘1 to ⌘7).
2. **Job:** choose an area. No action, no primary button.
3. **Data:** `agents.areaMode` (`automatic` default, `on`, `off`), the cached probe result
   `agents.detected`/`agents.detectedAt` (from `symbrain doctor --json`, any harness with
   `config_found`), the per-window `@SceneStorage("desk.area")`.
4. **States:** a hidden area is absent, never disabled. Agents is visible when mode is `on`, or
   `automatic` and detected; hysteresis keeps it while the user is inside it after detection
   flipped to false in this window (it is not kept across a relaunch). A restored `agents`
   selection that is no longer visible falls back to Workspace. The status line follows the area:
   Workspace shows vault health (unchanged), Agents shows `symbrain` reachability (checking, ready,
   not found, not responding, text plus tone, STATE-4). A missing `symbrain` shows **nothing** in
   Workspace.
5. **Density:** sidebar; the collapsed rail shows the two area icons only.
6. **Platform:** macOS. Keys: `agents.areaMode`, `agents.detected`, `agents.detectedAt`,
   `desk.area`. In a release build of A2.2 the Agents area is not available at all (no pages), so
   the switcher is never drawn and nothing changes; a Debug build shows it with
   `-agents.debugArea YES`.

## 2. Agents area content (A2.2 placeholder, Debug flag only)

1. **Destination:** Agents (area; its six destinations arrive in A2.3).
2. **Job:** none yet. The placeholder only lets the shell be exercised.
3. **Data:** none.
4. **States:** "No Content Yet" empty state (title, message that pages arrive in a later update,
   no action). No loading or error state exists because nothing loads.
5. **Density:** prose column.
6. **Platform:** macOS, compiled behind `#if DEBUG` and the `agents.debugArea` launch flag; a
   release build never shows it. No keys written.

## 3. Startup gate (changed: `ContentView`, `SymDeskApp`)

1. **Destination:** the whole window before any page.
2. **Job:** let Agents work without a document vault and without the `symdesk` core
   (decision D3, "Continue Without a Vault").
3. **Data:** `VaultConfig` (vault configured), `DeskCore.isReady`, visible areas.
4. **States:** with the switcher hidden the gate is today's: onboarding full window without a
   vault, "Connecting to SymDesk Core…" or "SymDesk Core Unavailable" full window without the
   core. With the switcher visible the same two states render **inside the shell, in the
   Workspace area**, so the user can switch to Agents. The Agents area never waits for either.
5. **Density:** centered empty state or onboarding scaffold.
6. **Platform:** macOS. No keys.

## 4. Settings ▸ Agents (new tab: `DeskSettingsTab.agents`, new `AgentsSettingsPage`)

1. **Destination:** the native Settings window, second tab (General, Agents, Rules, …); the raw
   value `agents` is persisted under `settings.selectedTab`. **The tab exists only where the Agents
   area has pages** (`DeskSettingsTab.available(agentsAvailable:)`, the same compile-time-gated
   condition as the area), so every release build of A2.2 has exactly the tabs it had before
   (General, Rules, Search Index, Companion Tools) and nothing runs `symbrain` from Settings (coordinator
   ruling on review finding I1). A stored `agents` selection opens General where the tab is absent.
2. **Job:** connect the app to `symbrain` and decide when Agents shows. No primary action
   (switches apply at once; Apply Path and Check Again are secondary).
3. **Data:** `symbrain version --json` (status), `symbrain doctor --json` (probe, on app launch
   when automatic, when the last result is older than one hour and on Check Again), the binary
   path override `brain.binaryPathOverride`.
4. **States:** CLI status checking / connected / not found / not responding / path not usable; probe
   line "Detected: …" / "No harness found" / "Checking…" / "Could not check: …"; `symbrain` missing
   shows the install hint instead of an error; a failed or unusable state shows a critical notice with
   the cause and the next step (STATE-3). The status keeps its last value while a background refresh
   runs and shows "checking" on the first load and after a changed path only. Connection shows the
   absolute path of the `symbrain` that runs. Disabled buttons say why in a caption (STATE-6); the path
   field is labelled "CLI Path" for VoiceOver. The override is an absolute path to an executable file
   (`~` is expanded); a relative, missing, folder or non-executable entry is reported as "path not usable"
   with the reason and is never replaced by another binary.
5. **Density:** form sections Visibility (mode as a three-way `SymairaSegmentedControl`,
   FORM-5), Connection (CLI Status, CLI Path, Use Auto-Detect, Apply Path).
6. **Platform:** macOS. Keys: `agents.areaMode`, `brain.binaryPathOverride`.

## 5. Commands

One new command group (`AreaCommands`): View menu entries "Show Workspace" (⌥⌘1) and "Show
Agents" (⌥⌘2, only when Agents is visible). ⌘1 to ⌘7 act on the selected area's destinations:
the Workspace publishes its destination binding, other areas publish none, so the numbers do not
act on a list that is not on screen. ⌘N stays `CommandGroup(replacing: .newItem)` and creates a
note in Workspace; from another area it first switches to Workspace. File drop is scoped to the
Workspace area. ⇧⌘N is not added (the D3b lifecycle defines no second window).

## 6. Implementation notes (A2.2)

- `Sources/SymDeskApp/Shell/`: `DeskArea.swift` (areas, mode, visibility rule, startup gate, ⌘N routing),
  `AgentsProbe.swift`, `BrainConnection.swift`, `AgentsAreaState.swift` (the only type Workspace code may read),
  `AreaSwitcher.swift` (switcher, focused value, `AreaCommands`), `AgentsAreaViews.swift`,
  `AgentsSettingsPage.swift`, `AppStatus.swift`, `BrainSettingsKeys.swift`.
- `AppStatus` is a **copy** of the Brain app's class, not a move: the Brain app keeps building from `brain/`
  until A5, and A2.2 does not touch `brain/Sources/SymBrainApp`. A2.3 removes the original with the pages.
- Probe errors and cancellations keep the last known result; an answer ("no harness", "symbrain missing")
  replaces it. A probe never runs at launch while the area has no pages or the mode is not automatic.
- The probe owns its process (`ProbeProcess`, a single-purpose stand-in until CoreKit's `CLIRunner` escalates
  SIGTERM to SIGKILL): cancelling, superseding or timing out terminates the process group (SIGTERM, grace,
  SIGKILL) and reaps it. At most one `symbrain doctor` runs at a time; after a failure automatic probes back off
  (60 s doubling to 10 min; reset by an answer or a changed path); a manual check is always allowed.
- `AgentsAreaState` observes nothing while the area has no pages; otherwise only the `agents.areaMode` value
  and the detection result, delivered on the main queue.
- `AreaShell` is the one value `ContentView` renders its area decisions from (areas, gate, ⌘1 to ⌘7, drop, ⌘K and
  editor menu items, ⌘N); ⌘K and the View menu's preview/inspector/AI-dock items are disabled while Agents is selected.

### Known items carried to A2.3 (review of A2.2, M5 and the remount)

- The Agents content has no unreachable state: it shows "No Content Yet" even when `symbrain` is missing. STATE-4
  wants the error state where content starts; the pages of A2.3 bring it.
- Switching areas remounts the Workspace content, so view-local state (grid filters, search text, scroll position,
  the Meetings model) is lost; editor text survives in `ContentViewModel`. Do not hide the Workspace with opacity
  (its key shortcuts and timers would stay live). Persist the state that matters per destination
  (`@SceneStorage` or the model) before the area is reachable in a release.
- Not in A2.2: the non-blocking schema-version notice in the Agents status line (needs an agreed expected
  schema number; `symbrain version --json` reports `schema_version`, Desktop has no constant for it).
- Guarded by `AgentBoundaryTests`: the Shell (and later `Agents/`, `Credentials/`) cannot name recording,
  dictation, text insertion or the `symdesk` core, and Workspace code reaches Agents only through `AgentsAreaState`.
