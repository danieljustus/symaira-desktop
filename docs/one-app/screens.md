# One app: screen cards for the area shell and the Agents pages (packages A2.2, A2.3, A2.4)

Cards in the six-line form of `symaira-corekit/swift/GUIDELINES.md` section 2 (pin `0.23.0`),
written before the code. They refine `navigation.md` sections 2, 3, 4.1 and 4.9 for what A2.2
shipped (the shell), A2.3 shipped (Agents ▸ Overview, Memory, Skills, Activity) and A2.4 ships (Agents ▸
Harnesses, Profiles; section 7). Credentials is its own area (A4): it is neither listed nor linked.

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
   `desk.area`, `desk.destination.agents`. **A2.3: the area is available in release builds** under
   the rule above; the A2.2 compile-time gate and the `-agents.debugArea` flag are gone. With
   `automatic` and no `symbrain` (or no harness config found) the area is hidden and the sidebar
   and the Settings tabs are the ones the app always had (A2.3 fix: unless a path is set or a harness
   was seen in this session, see the rule below the table). Behaviour table:

   | `agents.areaMode` | `symbrain` / probe result | Area | Settings ▸ Agents tab | Process at launch |
   | --- | --- | --- | --- | --- |
   | `automatic` (default) | not installed | hidden | hidden | none (file lookup only) |
   | `automatic` | installed, no harness config found | hidden | **visible** (the way to opt in; coordinator ruling M8) | `symbrain doctor --json` |
   | `automatic` | installed, a harness config found | visible | visible | `symbrain doctor --json` |
   | `on` | any | visible | visible | none |
   | `off` | any | hidden | **visible** (the tab that set it is the way back) | none |

   The Settings ▸ Agents tab is visible when any of these holds (`AreaVisibility.agentsSettingsTabVisible`):
   the area is visible; the mode is `on` or `off`; `symbrain` was found (a probe ended with anything but
   "no binary"); a binary path override is set; or a harness was detected earlier in this session (the
   cached answer the app started with counts), so a window that kept the area through the hysteresis
   never loses the tab under Check Again. Only `automatic` with no `symbrain`, no path and nothing seen
   keeps today's four tabs. "Open Settings" on the unreachable page therefore always lands on Agents
   (review I1).

   The rule in one line: the tab appears when `symbrain` is found, the mode is not automatic, or a
   path override is set. **Coordinator ruling (A2.3 re-review IMP-4, confirmed):** the path clause also
   holds when the override is set but `symbrain` is not found. That is the user's own explicit setting,
   and the only way out of a broken path from the unreachable page. It is not a default-visible change:
   with no path set the tab stays hidden. The area and harness-seen clauses are the hysteresis that
   keeps the tab while the area is kept or detection flips. Pinned by
   `AgentsVisibilityTests.testSettingsTabShowsForFoundModeNotAutomaticOrPathOverrideOnly` (the three
   conditions, the override that is not found, and the hidden default).

## 2. Agents area (A2.3: sidebar, pages, unreachable state)

**Sidebar.** Area switcher, header "Agents", six destination buttons (Overview, Harnesses, Profiles, Memory,
Skills, Activity; ids `symdesk-agents-nav-*`, icons `.dashboard`, `.terminal`, `.shieldCheck`, `.productBrain`, `.library`, `.history`),
one status line (`symdesk-agents-status`). ⌘1 to ⌘6 act on this list while Agents is selected.
The selection is `@SceneStorage("desk.destination.agents")`; an unknown stored value opens
Overview. Topography only behind Overview (SHELL-8).

**Pages** (moved from Brain with `git mv`; their own cards live in the file headers):

| Page | Job (primary action) | Data | States |
| --- | --- | --- | --- |
| Overview | gateway health, what needs attention; "Initialize Agents" only while not initialized | `symbrain version --json`, `doctor --json`, audit log | loading "Running health checks…", doctor error with Retry, not initialized, config unreadable; CLI missing → area-level unreachable state |
| Harnesses | keep harnesses in sync; "Sync Harnesses" (Dry Run on by default) | `symbrain doctor --json`, `profile list --json`; `sync`, `install`, `uninstall` only on demand | see section 7 |
| Profiles | create or inspect an exposure profile; "New Profile" | `symbrain profile list/show --json`; `profile add/remove` on demand | loading, none (title, message), CLI error with Retry; delete confirmed with "Delete Profile" |
| Memory | find, inspect, add memories; "New Memory" | `symbrain memory …` | opening the store, list loading, **list error in the list's place with Retry** (A2.3: a failed load no longer reads as "No Memories"), empty / no match; delete confirmed |
| Skills | see library and installs; "Sync Skills" on Installs (confirmed) | `symbrain skills …` | connecting, library loading, **library error with Retry**, empty / no match / no installs |
| Activity | find what an agent called; none | local JSONL audit log, no process | reading the log, no activity, no match; works whatever the CLI does |

**Capabilities.** The module sheets (Operate, Scope) open from Overview. Opening a sheet reads the
module switch and, only when the module is on, the doctor report, profile exposure and the audit
log. Operate doctor, Operate version check and Scope scan run **only from their buttons**; a
module that is off starts nothing (no doctor, no binary lookup, no audit read) and shows the
copyable enable command.

**Unreachable (STATE-4, review M5, M9).** Where `symbrain` cannot be used, the pages that need it
(Overview, Harnesses, Profiles, Memory, Skills) show one error state instead of starting a process. One noun: the user-facing
area is "Agents", and the binary `symbrain` appears only where the user must act. Titles (noun phrases, so
the plural area name needs no verb): "Agents Unavailable" (install command, searched locations), "Agents Not Responding" (cause and next step)
or "Agents Path Not Usable" (reason), each with Check Again (primary) and Open Settings. Subtitle:
"Agents cannot connect right now". Body copy names `symbrain` only in the install sentence and the
next step. The decision is the status line's (`AgentsReachability`), so the sidebar and the page
never disagree. Activity is always shown. Pages keep their own missing/error states for races.

**Keys, shortcuts.** ⌘R refreshes the page in front (View ▸ Refresh, only drawn while the switcher
is). ⌘N is the page's primary action while one is published (New Memory, Sync Skills, Initialize
Agents); a disabled page action disables ⌘N, a page without one falls back to New Note (which
switches to the Workspace first). Opening a page changes no harness, profile or MCP tool; writes are described in section 7.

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
   (`~/` is expanded; `~user` is not); a relative, missing, folder or non-executable entry is reported as
   "path not usable" with the reason and is never replaced by another binary. A caption sits next to the
   disabled Apply Path only where it is not obvious: "already applied" for a usable applied path, "applied
   but not usable" for an unusable one; an empty field with nothing applied has none.
5. **Density:** form sections Visibility (mode as a three-way `SymairaSegmentedControl`,
   FORM-5), Connection (CLI Status, CLI Path, Use Auto-Detect, Apply Path).
6. **Platform:** macOS. Keys: `agents.areaMode`, `brain.binaryPathOverride`.

## 5. Commands

One command group (`AreaCommands`): View menu entries "Show Workspace" (⌥⌘1), "Show Agents"
(⌥⌘2, only when Agents is visible) and, from A2.3, "Refresh" (⌘R, the page in front; drawn only
while the switcher is). ⌘1 to ⌘7 act on the selected area's destinations: the Workspace publishes
its destination binding (⌘1 to ⌘7), Agents publishes its own (⌘1 to ⌘6); never both, so the
numbers do not act on a list that is not on screen. ⌘N stays `CommandGroup(replacing: .newItem)`:
it runs the primary action of the page in front when one is published (Agents ▸ Memory "New
Memory", Skills "Sync Skills" on Installs, Overview "Initialize Agents" while not initialized) and
otherwise creates a note in the Workspace, first switching to it from another area
(`NewItemRouting`). A published but disabled page action disables ⌘N. File drop is scoped to the
Workspace area. ⇧⌘N is not added (the D3b lifecycle defines no second window).

## 6. Implementation notes

### A2.2 (shell)

- `Sources/SymDeskApp/Shell/`: `DeskArea.swift` (areas, mode, visibility rule, startup gate, ⌘N routing),
  `AgentsProbe.swift`, `BrainConnection.swift`, `AgentsAreaState.swift` (the only type Workspace code may read),
  `AreaSwitcher.swift` (switcher, focused values, `AreaCommands`, `NewItemRouting`, `MainWindowMount`),
  `AgentsAreaViews.swift` (area-only sidebar), `AgentsSettingsPage.swift` (page and `DeskSettingsHost`),
  `AppStatus.swift`, `BrainSettingsKeys.swift`, `BrainBinaryOverride.swift`, `ProbeProcess.swift`.
- Probe errors and cancellations keep the last known result; an answer ("no harness", "symbrain missing")
  replaces it. A probe runs at launch only in mode `automatic`.
- The probe and the status line own their process (`ProbeProcess`, a stand-in until CoreKit's `CLIRunner`
  escalates SIGTERM to SIGKILL): cancelling, superseding or timing out terminates the process group (SIGTERM,
  grace, SIGKILL) and reaps it. The parent pipe ends are close-on-exec; the leader is waited for with
  `waitid(WNOWAIT)`, its group is killed and it is reaped under the lock that guards late signals (A2.2 re-review
  N1). `symbrain version` for the status line goes through the same runner with a 10 s bound (N2). At most one
  `symbrain doctor` runs at a time; automatic probes back off after a failure (60 s doubling to 10 min; reset by an
  answer or a changed path); a manual check is always allowed.
- `AgentsAreaState` observes only the `agents.areaMode` value and the detection result, delivered on the main queue.
- `AreaShell` is the one value `ContentView` renders its area decisions from (areas, gate, ⌘1 to ⌘7 for the
  selected area, drop, ⌘K and editor menu items, ⌘N); ⌘K and the View menu's preview/inspector/AI-dock items are
  disabled while Agents is selected.

### A2.3 (pages)

- `Sources/SymDeskApp/Agents/`: `AgentsArea.swift` (destinations, reachability, sidebar, content, unreachable view),
  `Pages/{Overview,Memory,Skills,Activity}`, `Modules/` (Operate and Scope sheets and view models), `Shared/`
  (page helpers, `PageActions.swift`). All but `AgentsArea.swift` are `git mv` renames of `brain/Sources/SymBrainApp/…`.
- The page-action helpers (`PageAction`, `pageRefresh`, `pagePrimaryAction`) are shared by both hosts: the Desktop app
  merges them into `AreaCommands` and its ⌘N group, the Brain app into its `PageCommands`.
- `AppStatus` exists once, in `Shell/`; the Brain app compiles it (and `ProbeProcess`, `BrainBinaryOverride`) in place.
- Workspace state across an area switch: the Workspace content is still unmounted (not hidden). The values that
  matter are kept by `@RetainedState` in the window's `ContentViewModel`: document search text, sort and filter
  chips, graph filter/zoom/pan, history filter, selected notebook; a vault switch resets them. **Not retained:**
  scroll positions, and the Meetings page (`UI/MeetingsView.swift` belongs to the recording work, its model is
  created in the view). They reload from the core when the Workspace comes back.
- Guarded by `AgentBoundaryTests`: the Shell and `Agents/` cannot name recording, dictation, text insertion or the
  `symdesk` core, and no Workspace file except the two host files names a type of `Agents/` (those two only
  `AgentsDestination`, `AgentsSidebarView`, `AgentsAreaContent`); Workspace code reaches visibility only through
  `AgentsAreaState`.

## 7. Write pages: Harnesses and Profiles (A2.4)

Moved from `brain/Sources/SymBrainApp/Pages/{Harnesses,Profiles}` with `git mv`; the cards are in the file
headers. Neither page depended on Brain's `Destination` binding, so the move changed only copy ("Agents" for
"Symaira Brain"), the preference key, the confirmation rules below and the sync directory; Overview gained an
optional `openHarnesses` closure (the host owns navigation, like `openActivity`).

| Page | States |
| --- | --- |
| Harnesses | loading "Loading harnesses…"; "No Harnesses Detected" only when the harness list is empty (a list of instruction-only harnesses shows that section instead); doctor or profile-list error with Retry; sync error inline ("Sync Failed"); **no sync folder chosen** or **folder not found**: a warning notice, the Sync folder row with Choose… / Change…, Dry Run and Sync disabled; `symbrain` missing or hung is the area's unreachable state, the page starts no process then |
| Profiles | loading "Loading profiles…"; "No Profiles" with a New Profile button in the empty state (and in the toolbar); CLI error with Retry; unreachable as above |

**Writes and their confirmation (NN-8: the verb is in the button).**

| Action | Command | Asks first |
| --- | --- | --- |
| Sync Harnesses, Dry Run on | `symbrain sync --json --dry-run --project <dir>` | never; writes nothing; needs a chosen existing folder |
| Sync Harnesses, Dry Run off | `symbrain sync --json --project <dir>` | always: "Run a Live Sync?" naming the folder, with **Run Live Sync**; the confirmation is for that folder and is used up by that run, the next live sync asks again |
| Install or Change Profile, config file exists | `symbrain install --harness H --profile P` | "Replace the H Configuration?" with **Install Profile** (Brain asked only when `symbrain` was already installed) |
| Install into a harness without a config file | same | no: it creates the file |
| Uninstall | `symbrain uninstall --harness H` | "Uninstall Agents from H?" with **Uninstall** |
| Preview Install / Uninstall | same plus `--dry-run` | never |
| Delete Profile | `symbrain profile remove NAME --force` | "Delete Profile NAME?" with **Delete Profile** |

Dry Run is `@AppStorage("brain.syncDryRun")` in the Desktop domain and is on unless a stored `false` says
otherwise. Switching it on previews; switching it off only clears the preview and voids any pending
confirmation. **Sync never runs when the page opens**: opening runs `doctor --json` and `profile list --json`.

**The sync directory (finding, with evidence).** Brain's `SyncViewModel.syncWorkingDirectory` was the app's
own working directory (`/` for a Finder launch) and `CLIRunner` (CoreKit 0.23.0) sets no working directory
for its child, so the CLI inherited it. The CLI does depend on it:

- `brain/rust/symbrain-cli/src/sync_cli.rs:107` usage text: `-project string  project directory (default: current directory)`;
  `:118` `let mut project_dir = PathBuf::from(".")`; `:152-163` `-project`/`--project` (also `=` form) override it;
  `:238-241` an empty value also means `.`.
- `:245` `Source::new(Some(&project_dir))` reads the project instruction file
  (`brain/rust/symbrain-instructions/src/source.rs:112-114`, `project_dir/<PROJECT_DIR_NAME>/<PROJECT_FILE_NAME>`).
- `:294`, `:313`, `:344`, `:375` every instruction target is read and written under `project_dir`
  (`brain/rust/symbrain-adapter/src/target.rs:86-88` `project_dir.join(relative_path)`; relative paths
  `AGENTS.md`, `CLAUDE.md`, `.cursor/rules/symbrain.mdc` at `:254-257`).
- **Correction (A2.4 review I2):** the skills half is not cwd-independent. The library, base and home folders are
  resolved without `--project`, but the disabled-target list is read from `.symskills.toml` in the process working
  directory (`brain/rust/symbrain-cli/src/skills_cli.rs:78-85`, `skills_cli/env.rs:56-67` `go_getwd`, also
  `env.rs:259-267`); a `PWD` only counts when it names the cwd. There is no environment override for that file.

**The folder (A2.4-fix I1).** The user chooses it explicitly; there is no default (the home default of A2.4 is
withdrawn). The page has a Sync folder section (NSOpenPanel, directories only, Choose… / Change…), the choice is
remembered under the Desktop key `brain.syncProjectDirectory` (`AgentsPreferenceKey`), and it is validated as an
existing directory at every use (`SyncViewModel.status(of:)`, also when the app becomes active). The folder is
shown on the page, in the live-sync alert, in the "Live Sync Is On" notice and in the result footer (of the run
that produced it). With no folder, or a missing one, Dry Run and Sync are disabled and a notice explains why; no
process starts. The app passes it as `--project <dir>` (`SymBrainClient.sync(dryRun:projectDirectory:)`, a
required argument). Run against an isolated home, the CLI printed absolute targets with `--project` and
cwd-relative ones (`CLAUDE.md`) without it (`/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/a24/cli-sync-project-flag.txt`;
files-land-only-in-the-chosen-folder evidence: `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/a24-fix/cli-sync-cwd-isolation.txt`).

**Serialized (A2.4-fix I3).** Syncs run one at a time in `SyncViewModel`: a live sync is never overlapped or
cancelled (a preview or a second live request during it is refused, the Dry Run switch and the folder are
locked); a newer preview cancels an older one and the older completion is ignored (generation token). A result is
labelled with the mode and the folder that produced it.

**Open: the child's working directory (A2.4-fix I2, blocked on CoreKit).** `CLIRunner` has no working-directory
parameter in 0.23.0, 0.24.0 or `main` (`swift/Sources/SymairaCLIRunner/CLIRunner.swift`, `execute`, sets only
`executableURL`, `arguments`, `environment` and the pipes), and the CLI has no override for the project
`.symskills.toml` path. So the `symbrain sync` child still inherits the app's working directory, and so does every
other `symbrain` call of the app. Proposed CoreKit change: `currentDirectory: URL? = nil` on `run`,
`runAllowingFailure`, `runChecked` and `runDecoding`, applied as `process.currentDirectoryURL`; then
`SymBrainClient.sync` passes the chosen folder, which makes the cwd-relative config and `--project` agree.
Call sites that inherit the app's cwd today: every `SymBrainClient` call (init, version, doctor, profile
list/show/add/remove, install, uninstall, sync), `SkillsClient` (`brain/Sources/SymBrainCore/SkillsClient.swift`;
the Skills page's `symbrain skills sync` runs through `SkillsViewModel`, `ModuleViewModels.swift:1062,1077`, and
reads `.symskills.toml` from that cwd), `MemoryClient` and `VaultClient`. Only the skills commands and `sync`
read the cwd on the CLI side. A Finder launch starts in `/`.

### CPU spin (A2.3 fix)

Logs are in `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/a23fix/`. Debug build, default
settings, same harness.

| Build and condition | Main-thread CPU | Log |
| --- | --- | --- |
| `9a2e59f2e`, before the fix | 99-100 % for 22 s | `cpu-before-default.log` |
| `9a2e59f2e` plus the `isInserted` setter guard only | 88-97 % (22 samples) | `cpu-guard-only.txt` |
| Experiment E1: all three focused values nil; only Agents present; Area alone; Desk alone | 0 %; 0 %; 95 %; 97 % | `exp-e1-cpu.log` |
| Experiment E2: Area Equatable, Desk and Agents nil | 0 % | `exp-e2-cpu.log` |
| Final tree `59b4a036a`, default settings | 0.0 % for 22 s, thread list idle | `final-head-cpu-after-default.log` |
| Release configuration | not measured | none |

- **Cause (measured):** focused scene values that compare unequal on every evaluation. A changed focused
  value re-evaluates the `App` body, and a new `Binding` or closure is unequal each time. Fixed in
  `56ae552d8`: `FocusedSelection` and `AreaNavigation` compare by their data, and `PageAction` compares by
  title and enabled state.
- **Not the cause:** the `isInserted` setter write loop. With only the setter guard the app still spun
  (row 2). The guard (`MenuBarItemPolicy`) stays as defence in depth against a write loop through the
  binding; it is not the CPU fix.
- **Open:** the Release build is not measured (same scene graph). Release is a gate for the first build
  with D3b-1. An Equatable-only run without the setter guard was not measured on its own.
- **Rule:** a focused value compares by data, and the function it carries acts through state or reference
  types. `PageAction` equality is a convention: a page that captures a changing `let` without an identity
  reset would run an old closure. `AgentsArea` rebuilds the pages on `connection.generation`, which keeps
  the captured client in step. No test pins that rule yet.
- The 59b4a036a measurement covers the scene code of that commit. The copy and comment changes of
  A2.3-fix3 do not touch scene code.

### Known items

- Not in A2.3: the non-blocking schema-version notice in the Agents status line (needs an agreed expected schema
  number; `symbrain version --json` reports `schema_version`, Desktop has no constant for it).
- Memory ▸ Rules/Queries/Health and Skills ▸ Installs/Log/Health still show their error as a notice above an
  empty section (only the primary lists, Memories and Library, put the error in the list's place).
- Activity has no error state by design: an unreadable audit directory reads as "No Activity Yet" (the reader
  returns an empty list).
- Resolved in the A2.3 fix: the Settings ▸ Agents tab now shows when `symbrain` is found, a path is set or a
  harness was seen in the session (review I1, M8); the opt-in no longer needs `defaults write`.
- "No process at launch" is not absolute: a window that restores `desk.area = agents` (SceneStorage) shows
  the Agents page at launch, so its sidebar checks `symbrain version` and the page loads (doctor, audit).
  That is the user's own last view; every other launch starts nothing but the automatic-mode doctor probe.
  The version check is one run: concurrent callers share it (review M1, M2).

### Known gaps (CoreKit; text for the coordinator to file, not filed)

**symaira-corekit: `CLIRunner` cancellation must escalate to SIGKILL, use a process group and reap.**
`SymairaCLIRunner.CLIRunner` (0.23.0, `CLIRunner.swift:103-108`) calls `process.terminate()` on cancellation or
timeout and then waits for the child. A tool that ignores SIGTERM keeps its task alive forever and a descendant
can outlive it. Wanted: start the child in its own process group, send SIGTERM to the group, SIGKILL after a
grace period (configurable, default 2 s), reap with `waitid(WNOWAIT)` before the final `killpg`, mark the parent
pipe ends close-on-exec, and return a distinct timeout error. Consumer: `symaira-desktop`
`Sources/SymDeskApp/Shell/ProbeProcess.swift` (about 250 lines, kept until this lands; `// ponytail:` note in the
file). Acceptance: the consumer's `ProbeProcessTests` pass against `CLIRunner` and the file is deleted.
