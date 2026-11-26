# One app: parity list (Abgleichliste)

Every feature of the Brain macOS and iOS apps, its new place in the Desktop apps, and its status. Source detail is in
`inventory.md`; the target structure is in `navigation.md`. Section 5 tracks which rows are implemented (updated in
A5a-2, when the standalone Brain apps retired).
Status values:

- **keep** — moves as is (the page or code is reused; copy adapted only for the new product name).
- **merge** — folds into an existing Desktop feature; one implementation remains.
- **change** — keeps the function but the behavior changes (reason given).
- **drop** — removed, with a reason.

**LOSS** in the last column marks a row whose removal or weakening would lose a function; those rows need Daniel's decision and
the proposal is to keep the function (the proposal is stated in the row). Section 3 lists them together.

## 1. macOS

| # | Brain feature (source) | New place in the Desktop app | Status | Loss? |
| --- | --- | --- | --- | --- |
| M1 | Overview: gateway health tiles and attention notice (`OverviewSections.swift:7-77`) | Agents ▸ Overview | keep | |
| M2 | Overview: Initialize Symaira Brain, `symbrain init` (`OverviewPage.swift:53,106`) | Agents ▸ Overview; also offered in Settings ▸ Agents while not initialized | keep | |
| M3 | Overview: External Services list with versions and install hints (`:81-93`) | Agents ▸ Overview | keep (the vault row links to the Credentials area) | |
| M4 | Overview: Harnesses summary (`:95-104`) | Agents ▸ Overview | keep | |
| M5 | Overview: Optional Modules rows and module sheets: switch state, managed binary and provenance, profile exposure, Operate doctor and version check, Scope scan (`:106-130`, `ModuleSheet.swift:24-119`) | Agents ▸ Overview "Capabilities" (Browse row added, display only) | keep | |
| M6 | Module sheet: "Build From Source" with checkout picker and `symbrain setup --from-source … --modules …` (`ModuleSheet.swift:181-206`, `ModuleSourceBuild.swift:64-65`) | Agents ▸ Overview ▸ Capabilities, until a release that bundles the modules is published and verified (contract section 10: managed download and per-module install choice retire then) | keep for now, drop after bundling is verified | **LOSS if dropped early**: it is the only GUI route to install Operate/Scope today. Keep until the built-in release exists |
| M7 | Overview: enabling a module is a copyable command `symbrain config set modules.<m> true` (`OperateViewModel.swift:312`, `ModuleSheet.swift:141`) | same sheet; a real switch is a later package once built-in delivery is published | keep | |
| M8 | Overview: Configuration card with three folders and Create Folder (`:132-161`) | Agents ▸ Overview | keep | |
| M9 | Overview: Recent Activity, six rows, link to Activity (`:163-190`) | Agents ▸ Overview | keep | |
| M10 | Missing-CLI diagnostic "Searched Locations" (`OverviewPage.swift:142`, `SymBrainClient.swift:65-93`) | Agents ▸ Overview and Settings ▸ Agents | keep (rewrite the text for the bundle-first order, `module-plan.md` section 3) | |
| M11 | Harnesses: list with status, Install / Change Profile menu, preview sheet, Uninstall with alert (`HarnessesPage.swift`, `HarnessRows.swift`, `HarnessPreviewSheet.swift`) | Agents ▸ Harnesses | keep | |
| M12 | Harnesses: Sync Harnesses, Dry Run toggle (default on, persisted `syncDryRun`), live sync confirmation (`HarnessesPage.swift:16-100`) | Agents ▸ Harnesses | keep; key renamed `brain.syncDryRun`; `BrainSettingsMigration` (A5a-1) copies only a stored `true`, a stored `false` is not carried over | |
| M13 | Harnesses: instruction-only harness section (`:157-163`) | Agents ▸ Harnesses | keep | |
| M14 | Profiles: cards, per-server exposure, Show Tools, New Profile sheet with template, Delete (`ProfilesPage.swift`, `NewProfileSheet.swift`) | Agents ▸ Profiles | keep | |
| M15 | Memory: Memories table, search, scope filter, New Memory (kind, staged), delete (`MemoryPage.swift`, `MemorySections.swift`) | Agents ▸ Memory | keep | |
| M16 | Memory: Rules, Queries (query log), Health (doctor) (`MemoryPage.swift:14-23`) | Agents ▸ Memory sections | keep | |
| M17 | Skills: Library, Installs with sync preview and confirmed sync, Log, Health (`SkillsPage.swift:14-208`) | Agents ▸ Skills | keep | |
| M18 | Activity: audit log table with server and profile filters (`ActivityPage.swift`) | Agents ▸ Activity | keep | |
| M19 | Credentials: availability states, install hint for `symvault` (`CredentialsPage.swift:93-111`) | Credentials area ▸ `Sources/SymDeskApp/Credentials/CredentialsPage.swift` | keep | |
| M20 | Credentials: unlock with passphrase over stdin and session length, Lock Vault (`:139-183`, `VaultClient.swift:119-143`) | Credentials area ▸ `Sources/SymDeskApp/Credentials/CredentialsPage.swift` + `Sources/SymBrainCore/VaultClient.swift` | keep | |
| M21 | Credentials: Entries table, search, detail column, context menu Copy Path / Delete (`CredentialEntries.swift`) | Credentials area ▸ Entries (`Sources/SymDeskApp/Credentials/CredentialEntries.swift`) | keep | |
| M22 | Credentials: create (with password generator, type, auto-rotate), edit, delete with verification (`CredentialSheets.swift`, `VaultClient.swift:165-279`) | Credentials area ▸ Entries (`Sources/SymDeskApp/Credentials/CredentialEditor.swift`, `Sources/SymBrainCore/VaultCredentialEditing.swift`) | change: edit starts with an empty metadata-only draft | |
| M23 | Credentials: masked fields, per-field Show and Hide, 30 s auto-hide (`CredentialEntries.swift:140-173`, `ModuleViewModels.swift:823-847`) | Credentials area ▸ Entries (`Sources/SymDeskApp/Credentials/CredentialValues.swift`, `Sources/SymBrainCore/VaultBoundValueRunner.swift`, `VaultValueVisibility.swift`) | **change**: each reveal is approved by the pinned `symvault` and auto-hides after 30 s; no unapproved `get` in the Desktop app | |
| M24 | Credentials: copy of a revealed field and of a TOTP code with concealed 30 s clipboard (`ModuleViewModels.swift:898-921,1100-1166`) | Credentials area ▸ Entries + app entry startup recovery (`Sources/SymDeskApp/SymDeskApp.swift`); `Sources/SymBrainCore/VaultRequestBudget.swift` | **change**: `symvault` owns the concealed clipboard; the app writes no pasteboard and settles only its exact receipt/token | |
| M25 | Credentials: TOTP code display with countdown (`CredentialEntries.swift:84-95`) | Credentials area ▸ Entries (`Sources/SymDeskApp/Credentials/CredentialValues.swift`, `Sources/SymBrainCore/VaultValueVisibility.swift`) | **change**: one approved code per operation, earlier CLI deadline; no second code request | |
| M26 | Credentials: Requests (pending agent approvals) with explicit review step and Allow Read / Allow Write / Deny (`CredentialRequests.swift:11-90`, `VaultClient.swift:301-312`) | Credentials area ▸ Requests (`Sources/SymDeskApp/Credentials/CredentialRequests.swift`) | keep (human privilege lives only in this GUI path, never in an agent profile) | |
| M27 | Credentials: Import (choose files, preview, stage for review, mark reviewed, import reviewed batch) (`CredentialRequests.swift:100-200`, `VaultClient.swift:421-454`) | Credentials area ▸ Import (`Sources/SymDeskApp/Credentials/CredentialRequests.swift`) | keep | |
| M28 | Credentials: vault initialization, backup/export, recovery, grants | **not in the Brain page**; `VaultClient.swift` has no such command | n/a (inventory item for the section 3 retirement gate, A4) | not a loss of the Brain app; a gap for retiring the Vault app |
| M29 | Settings: appearance picker, key `symbrain_appearance` (`SettingsView.swift:31-36`) | Desktop's existing picker, key `symdesk.appearance` | merge (value migrated once only if Desktop's key is unset) | |
| M30 | Settings: CLI status, CLI path override, Use Auto-Detect, Apply Path (`:54-84`) | Settings ▸ Agents ▸ Connection | keep; key `brain.binaryPathOverride` (migrated) | |
| M31 | Settings: Check on Launch, Check for Updates, Skip, Install, Relaunch (`:94-140`, `ViewModels.swift:235-330`) | Settings ▸ General ▸ Updates, retargeted to `symaira-desktop` releases | merge (Desktop has no in-app update path; the Brain implementation becomes the single one) | **LOSS if dropped**: Brain users would lose in-app updates; proposal: keep (retarget) |
| M32 | Settings: About with app, CLI, platform and JSON schema versions (`:144-162`) | Settings ▸ General ▸ About (one block for app, `symdesk`, `symbrain`, platform) | merge | |
| M33 | Sidebar CLI reachability status line (`BrainWorkspace.swift:65-73`, `AppStatus.swift`) | Agents area status line | keep | |
| M34 | Window: second window with ⇧⌘N New Window (`FocusedActions.swift:78`) | one app window; Desktop deliberately replaced New Window with New Note (`SymDeskApp.swift:101-103`) | change (keep only if the d3b1 lifecycle allows a second window) | **LOSS** (minor); proposal: keep if safe, otherwise accept the drop |
| M35 | Menu: ⌘N page primary action, ⌘R Refresh (`FocusedActions.swift:66-87`) | merged command group (`navigation.md` section 5) | merge | |
| M36 | Menu: ⌘1 to ⌘7 destinations (`SymBrainApp.swift:71`) | `SymairaCommands` over the selected area's destinations | merge | |
| M37 | Persisted destination `brain.destination` (`BrainWorkspace.swift:11`) | `desk.area`, `desk.destination.<area>` | drop (window state, not user data) | |
| M38 | Window minimum 960 x 600 (`SymBrainApp.swift:57`) | Desktop's 840 x 560 | drop (shell rule SHELL-4) | |
| M39 | Product icon and name "Symaira Brain" in the sidebar header (`BrainWorkspace.swift:37-48`) | Agents area title "Agents"; the product is Symaira Desktop | drop | |
| M40 | Separate app identity: `com.symaira.brain`, "Symaira Brain.app", cask `symbrain`, Dock icon | `com.symaira.desktop` / "Symaira Desktop" | drop (contract section 10; stub cask per A5; store record is a maintainer decision) | **LOSS** only for users who run Brain **without** Desktop's vault onboarding; handled by D3 (Agents and Credentials usable without a vault) |
| M41 | macOS 14 support of the Brain GUI (`brain/project.yml:38,69,95`) | Desktop requires macOS 15 (`project.yml:5`) | change | **LOSS** for Sonoma users of the GUI (the CLI keeps working); proposal: accept, state it in the release notes. Note the Desktop cask still says `depends_on macos: :sonoma` while the app needs 15 (`Casks/symdesk-app.rb`, `project.yml:5`): fix independently |
| M42 | Brain app works with **no** vault, no document store | Desktop shows onboarding and a "core unavailable" screen before anything (`SymDeskApp.swift:22-31`, `ContentView.swift:26-29`) | change | **LOSS** unless the gate is relaxed: proposal "Continue Without a Vault" and area-independent readiness (D3) |
| M43 | SymBrainCore tests (13 files) and the contract scheme with real `symbrain` (`brain/project.yml:155-166`) | `SymBrainCoreTests` target in the Desktop project | keep | |
| M44 | Unused `SymairaDaemonKit` dependency (`brain/project.yml:33,58,89`) | not carried over | drop (no import found) | |

## 2. iOS (`SymBrainMobile`, `com.symaira.brain.mobile`)

| # | Brain feature (source) | New place in the Desktop iOS app | Status | Loss? |
| --- | --- | --- | --- | --- |
| I1 | Overview: read-only notice, State Cores, How It Works (`MobileRootView.swift:62-89`) | Settings ▸ Agents ▸ About, shown only when `agents.areaMode == on` | keep (copy adapted) | |
| I2 | Tools: `SymairaToolRegistry.active` with MCP badge (`:94-110`) | same screen, section "Symaira Tools" | keep (adds `SymairaToolKit` to the iOS target) | |
| I3 | Setup: six steps with copy buttons (`:114-173`) | same screen, section "Set Up on Your Mac" | keep | |
| I4 | Three-tab shell with topography on Overview (`:34-48`) | Desktop iOS tab bar (five tabs, unchanged) | drop (no new tab; a sixth collapses into "More") | |
| I5 | Standalone iOS app `com.symaira.brain.mobile` (App Store / TestFlight listing) | none; closes brain#409 as obsolete (coordinator's statement; I could not verify the issue text offline) | drop | **LOSS** only of a separate listing; the three screens survive. Retiring the listing is a maintainer decision |
| I6 | iOS 17 deployment (`brain/project.yml:119`) | iOS 18 (`project.yml:198`) | change | **LOSS** for iOS 17 devices of the standalone app; accepted (informational content now in Desktop), note in release notes |

## 3. Potential function losses (decisions for Daniel)

1. **M23, M24, M25** — resolved in D1–D8 and carried into Desktop in A5a-2: reveal, copy and TOTP require a per-operation
   approval by the pinned `symvault`; the app never reads or writes a secret value itself. The copy-recovery warning at
   launch moved to the Desktop app entry. No function loss remains for these rows.
2. **M6** — Build From Source for Operate and Scope. Recommended: keep until a release that bundles the modules is published and verified.
3. **M31** — in-app update for Brain users. Recommended: keep, retarget to the Desktop release stream.
4. **M34** — second window (⇧⌘N). Recommended: keep if the d3b1 lifecycle allows; minor.
5. **M40, M42** — resolved in A2.2/A5a-2: Agents and Credentials work without a vault or `symdesk` core (D3).
6. **M41, I6** — macOS 14 and iOS 17 support end for the GUI. Recommended: accept and announce.
7. **I5** — the separate Brain iOS listing ends. Recommended: accept; the content moves into Desktop Settings.

## 4. Counts (computed from the tables above by the first word of the status column)

macOS: 44 rows: keep 26, merge 5, change 7, drop 5, n/a 1 (M28, the vault gap list for A4).
iOS: 6 rows: keep 3, change 1, drop 2.
Rows marked LOSS after A5a-2: M6, M31, M34, M40, M41, I5, I6 (7 rows). M23, M24, M25, M42 are implemented and no longer a loss; the remaining rows are release/acceptance decisions in section 3.

## 5. Implementation status (macOS rows; updated in A5a-2)

"Done" means the function exists in the Desktop app at the stated place and has tests; the disposition columns above do
not change. Files are under `Sources/SymDeskApp/`, `Sources/SymBrainCore/` and `Tests/SymBrainCoreTests/`. Since A5a-2
there is no Brain app target: every row's Desktop location is the only implementation.

| # | Status | Where / note |
| --- | --- | --- |
| M1 | done (A2.3) | `Agents/Pages/Overview/OverviewSections.swift` (moved, `git mv`) |
| M2 | partial (A2.3) | Overview: "Initialize Agents" (copy renamed from "Initialize Symaira Brain"); the Settings ▸ Agents offer is still open: A2.5 did not add it (no initialization state is read in Settings; see the A2.5 notes in `module-plan.md`) |
| M3 | partial (A2.3) | External Services list moved; the vault row has no link to the Credentials area until A4 |
| M4 | done (A2.3, A2.4) | Overview ▸ Harnesses summary; since A2.4 its footer and a "Manage Harnesses" button point to the Harnesses page |
| M5 | done (A2.3), Browse row open | `Agents/Modules/ModuleSheet.swift` and the Operate/Scope view models (moved). Probes run only from their buttons; a module that is off starts nothing. The Browse row is not added yet |
| M6 | done (A2.3) | "Build From Source" stays in the moved sheet |
| M7 | done (A2.3) | the enable command is shown and copyable |
| M8 | done (A2.3) | Overview ▸ Configuration |
| M9 | done (A2.3) | Overview ▸ Recent Activity; "Show All Activity" calls `openActivity` (host owns navigation) |
| M10 | done (A2.3) | `AgentsArea.swift` `AgentsUnreachableView` (install command, searched locations, Check Again, Open Settings) and the page-level states; `binarySearchDiagnostic` is bundle-first since A2.2 |
| M11 | done (A2.4) | `Agents/Pages/Harnesses/` (moved, `git mv`); list, Install / Change Profile menu, preview sheet, Uninstall; an install into an existing config file, an uninstall and a live sync each need their alert with the verb in the button (`HarnessActionPolicy.swift`) |
| M12 | done (A2.4, corrected by A2.4-fix) | Dry Run default on, key `brain.syncDryRun` (`AgentsPreferenceKey`); sync never runs on open; every live sync asks again, for the folder it was confirmed for; `symbrain sync` always gets an explicit `--project`: the folder the user chose (NSOpenPanel, key `brain.syncProjectDirectory`, no default, checked on every use, shown on the page, in the alert and in the result footer, Change… action). Without a chosen existing folder both Dry Run and Sync are disabled with an explanation. Syncs are serialized (a live sync is never overlapped, a newer preview supersedes an older one). **Open (needs CoreKit):** the child still inherits the app's working directory, which the CLI reads `.symskills.toml` from; see screens.md |
| M13 | done (A2.4, A2.4-fix) | instruction-only section moved with `HarnessesPage.swift`; the empty state "No Harnesses Detected" now needs an empty harness list, so a list of instruction-only harnesses no longer shows it |
| M14 | done (A2.4) | `Agents/Pages/Profiles/` (moved); cards, per-server exposure, Show Tools, New Profile sheet, Delete Profile confirmation (`profile remove NAME --force`) |
| M15, M16 | done (A2.3) | `Agents/Pages/Memory/` (moved); a failed list load now shows the error with Retry instead of "No Memories" |
| M17 | done (A2.3) | `Agents/Pages/Skills/` (moved); same error rule for the library |
| M18 | done (A2.3) | `Agents/Pages/Activity/` (moved); works without the CLI |
| M19–M28 | done (A5a-2) | Credentials moved with `git mv` from `brain/Sources/SymBrainApp/Pages/Credentials` to `Sources/SymDeskApp/Credentials`; it is the single page of the new Credentials area (`Shell/CredentialsAreaState.swift`, `Shell/CredentialsAreaViews.swift`, `ContentView.swift`, `SymDeskApp.swift`). Visibility follows `credentials.areaMode` with a file-only pinned `symvault` check and an always-available Show Credentials Area control in Settings ▸ General (so the install hint is reachable when symvault is absent). Tests: `CredentialsAreaShellTests` plus the D1–D8 cases in `Tests/SymBrainCoreTests` |
| M29 | done (A2.5), migration done (A5a-1) | Desktop's existing appearance picker (Settings ▸ General, key `symdesk.appearance`) is the one picker; `BrainSettingsMigration` copies `symbrain_appearance` once, only when Desktop's key is unset |
| M30 | done (A2.2, A2.5) | Settings ▸ Agents ▸ Connection (`Shell/AgentsSettingsPage.swift`); A2.3 fixed the captions and the `~user` message; A2.5 added the Version and JSON Schema rows (from `symbrain version --json`, `AppStatus.versionInfo`) and the non-blocking notice for a schema or release difference (`BrainCompatibility`) |
| M31 | done (A2.5), retargeted | Settings ▸ General ▸ Updates (`Updates/DeskUpdatesAboutSections.swift`, `Updates/DeskUpdateModel.swift`): Check on Launch (default off, key `com.symaira.desktop.autoCheckEnabled`), Check for Updates, Skip This Version (`com.symaira.desktop.updateSkippedTag`), Install, progress, relaunch. Releases come from `danieljustus/symaira-desktop`; the installer is Desktop's `UpdateInstaller` on the release asset `SymDesk-<v>.zip`, not Brain's default `UpdateApplier`. Install is refused, with the reason, for a Homebrew-managed app (cask receipt or Homebrew path), a translocated copy, a copy that is not a release install, an unsigned running app, and a release without the ZIP. The new app must carry the running app's Team ID and chain to Apple's root. Brain's update code was removed with the Brain app target in A5a-2; `Sources/SymBrainCore` contains no `UpdateApplier`/`UpdateChecker` use. |
| M32 | done (A2.5) | Settings ▸ General ▸ About: app version (build), `symdesk` and `symbrain` versions with JSON schema (each from `version --json`, each with an unavailable state; `symbrain` is not run while the Agents area is hidden) and the platform |
| M33 | done (A2.2/A2.3) | Agents sidebar status line (`symdesk-agents-status`), one `AppStatus` for both apps; the version call is bounded and killable |
| M34 | decided (A2.2) | no second window; ⇧⌘N is not added |
| M35 | done (A2.3) | ⌘R (View ▸ Refresh) and ⌘N (page primary action, else New Note) in `AreaCommands` / `NewItemRouting`; the helpers are `Agents/Shared/PageActions.swift` |
| M36 | done (A2.3, six destinations since A2.4/A2.5) | ⌘1 to ⌘6 over the six `AgentsDestination` cases while Agents is selected (the Workspace keeps ⌘1 to ⌘7) |
| M37 | done (A2.2/A2.3) | `desk.area`, `desk.destination.agents` |
| M38 | done (A2.2) | Desktop's 840 x 560 minimum |
| M39 | done (A2.3) | area title "Agents" |
| M40 | done (A5a-2), release decision remains | one app identity `com.symaira.desktop`; the Brain bundle id, cask and Dock icon are retired. The separate cask stub stays a maintainer decision. |
| M41 | done (A5a-2), release note remains | the Desktop GUI requires macOS 15; announce that the standalone Brain GUI no longer supports Sonoma |
| M42 | done (A2.2) | startup gate relaxed (D3) |
| M43 | done (A2.1, moved A5a-2) | `Sources/SymBrainCore` and `Tests/SymBrainCoreTests` in the root project, built by schemes `SymBrainCore` and `SymBrainCoreContract` of `SymDesk.xcodeproj` |
| M44 | done (A2.1) | not carried over |

Every Brain page file that moved in A2.3 maps to a row above: `Pages/Overview` (M1–M5, M8–M10), `Pages/Memory` (M15, M16),
`Pages/Skills` (M17), `Pages/Activity` (M18), `Modules` (M5–M7), `Shared` (all pages; `FlowLayout` is now `BadgeFlowLayout`,
`CommandLineView` is now `CopyableCommandView`). A2.4 moved `Pages/Harnesses` (M11–M13) and `Pages/Profiles` (M14);
`Pages/Credentials` (M19–M28) moved to `Sources/SymDeskApp/Credentials` in A5a-2 and is hosted by the Credentials area.

## 6. Implementation status (iOS rows; updated in A5a-2)

Files are under `Sources/SymDeskMobile/`. The standalone `SymBrainMobile` target and `brain/Sources/SymBrainMobile` were removed in A5a-2; this screen is the only iOS implementation.

| # | Status | Where / note |
| --- | --- | --- |
| I1 | done (A3) | `MobileAgentsView.swift`: read-only notice, State Cores, How It Works; copy says "Symaira Desktop" / "Agents". Reached from Settings ▸ Agents, a row that exists only when `agents.areaMode == on` (`MobileAgentsPreference`, `MobileRootView.swift` `MobileSettingsView`) |
| I2 | done (A3) | same screen, section "Symaira Tools" (`SymairaToolRegistry.active`, MCP badge); `SymairaToolKit` added to the `SymDeskMobile` target, CoreKit stays at exact 0.23.0 |
| I3 | done (A3) | same screen, section "Set Up on Your Mac": six steps; each copy button has the accessibility label "Copy <step> Command" and a 44 pt tap area (`CopyCommandButton`; `SymairaIconButton` only taps on the glyph, see the CoreKit gap note in the A3 report) |
| I4 | done (A3) | no new tab; the tab bar keeps Overview, Notes, Documents, Ask, Settings |
| I5 | done (A5a-2), listing decision remains | `SymBrainMobile` and its TestFlight workflow are gone; the three screens live in Settings ▸ Agents |
| I6 | accepted (A5a-2, release note) | iOS 18 floor of `SymDeskMobile`; the informational content is unchanged |

The visibility rule (absent by default, shown only for the exact value `on`, hidden for `automatic`, `off` and any other value) is covered by `Tests/SymDeskMobileTests/MobileAgentsVisibilityTests.swift` against an isolated defaults suite.

### Settings migration (A5a-1)

| Row | Status | Where |
| --- | --- | --- |
| M12, M29, M30, M31 (settings) | done (A5a-1) | `Shell/BrainSettingsMigration.swift`, run from `main.swift` before the first scene; tests `BrainSettingsMigrationTests` (28). Copies `binaryPathOverride` (only an executable file, otherwise dropped and named in the notice), `syncDryRun` (only `true`), `symbrain_appearance` (Desktop wins) and `com.symaira.brain.autoCheckEnabled` into the Desktop keys; drops `updateSkippedTag`; `brain.destination` is not migrated. Copy never move, never overwrites a Desktop key, marker `brain.migration.v1` (delete it to run again), Brain domain only read. One-time non-blocking notice at the top of the main window (`BrainMigrationNoticeBanner`, key `brain.migration.notice`), also the Dry Run note. No Brain keys: marker only, no notice. |
| Repo build of the old app | note | The old Brain app built from this repository since A2.4 stores Dry Run as `brain.syncDryRun` and the sync folder as `brain.syncProjectDirectory` in `com.symaira.brain`. The migration reads both Dry Run keys (any stored `false` wins) and never carries the sync folder (the released app had none). |

## 7. A5a-2 app retirement: where every entry-point duty lives

The standalone `SymBrain` and `SymBrainMobile` targets, `brain/SymBrain.xcodeproj` and `brain/project.yml` are removed.
`Sources/SymBrainCore` and `Tests/SymBrainCoreTests` moved with `git mv` into the Desktop root and are built by the
`SymBrainCore` and `SymBrainCoreContract` schemes of `SymDesk.xcodeproj`.

| Brain duty before A5a-2 | Desktop home | Function |
| --- | --- | --- |
| `SymBrainApp.init`: `VaultPromptLifetime.installApplicationTerminationObserver()` | `Sources/SymDeskApp/SymDeskApp.swift` `init` | synchronous TERM/KILL/reap of owned credential children at quit; Desktop is now the only consumer, and `VaultPromptLifecycleTests` keeps the assertion for it |
| `SymBrainApp`: `copyRecovery.recoverOnLaunch` + "Clipboard May Still Hold a Copied Value" notice | `Sources/SymDeskApp/SymDeskApp.swift` window `.task` + `.safeAreaInset` | exact-receipt/token settlement at launch; no unpinned clipboard clear |
| `SymBrainApp`: `ClientHolder` rebuilt on `binaryPathOverride` change | `Sources/SymDeskApp/Shell/BrainConnection.swift` (`apply(binaryPath:)`, `generation`) | the same validated override, bundle-first lookup, one client per generation |
| `SymBrainApp`: `AppStatus` probe | `Sources/SymDeskApp/Shell/AppStatus.swift`, `BrainConnection.status`, `AgentsProbe` | bounded, killable `symbrain version --json` status and detection |
| `SymBrainApp`: `checkForUpdatesOnLaunch()` against `symaira-brain` | `Sources/SymDeskApp/Updates/DeskUpdateModel.swift` | check/skip/install against `symaira-desktop` with the stronger installer |
| `SymBrainApp`: appearance apply and `symbrain_appearance` | `SymDeskApp.swift` + `BrainSettingsMigration` to `symdesk.appearance` | one picker, migrated once |
| `SymBrainApp`: `WindowGroup`, settings scene, `SymairaCommands`, `PageCommands` | `SymDeskApp.swift`, `ContentView.swift`, `Shell/AreaCommands.swift`, `UI/DeskSettingsView.swift` | one app window, native Settings, merged command group |
| `SymBrainApp/Pages/Credentials` (five files) | `Sources/SymDeskApp/Credentials/` + `Shell/CredentialsAreaState.swift` / `CredentialsAreaViews.swift` | the Credentials area's single page, visible when the pinned `symvault` is found or `credentials.areaMode == on` |
| `Settings/SettingsView.swift`, `Settings/BrainUpdateViewModel.swift`, `Shell/{BrainWorkspace,Destination,FocusedActions}.swift` | `UI/DeskSettingsView.swift`, `Updates/`, `ContentView.swift`, `Shell/DeskArea.swift`, `Shell/AreaSwitcher.swift` | settings tabs, updates, shell, destinations and commands (rows M29–M39) |
| `SymBrainMobileApp.swift` system tint + `MobileRootView.swift` three screens | `Sources/SymDeskMobile/SymDeskMobileApp.swift`, `MobileAgentsView.swift` | the same static content in Settings ▸ Agents (rows I1–I3) |
| `gui` CI job building both apps | `.github/workflows/brain-ci.yml` job `Brain Core (Desktop)` | builds/tests `SymBrainCore` and the contract scheme through `SymDesk.xcodeproj`; required-check rename proposed in `r2a/ruleset-proposal-a5a2.json` |
