# One app: inventory of the Brain apps and the Desktop apps

Package A1 of stage 3 of contract PB-2026-09-09 revision 8, section 10.
Scope: documentation only. Every claim about code carries `path:line`, read at
foundation `ca2ecbbb` (Desktop `main` 49a9d452 plus the `brain/` import). Paths
are relative to the repository root. "Brain app" means `brain/Sources/SymBrainApp`
(macOS), "Brain mobile" means `brain/Sources/SymBrainMobile` (iOS).

## 0. Facts that shape the plan

- Both XcodeGen specs pin CoreKit exactly `0.23.0`: `project.yml:17`, `brain/project.yml:17`.
- GUI review baseline (`gui-review.py`, run at the foundation): Brain app 27 files, 0 findings;
  Desktop app 68 files, 1 `info` (`Sources/SymDeskApp/UI/LiquidGlass.swift:29`, MOTION-4 shadow);
  Brain mobile and Desktop mobile: 5 project-level `info` each (KEY-1, SHELL-9, POINTER-2,
  POINTER-3, SHELL-7), none of them a defect on iOS. Nothing needs fixing before the move.
- The Brain app talks to **only processes and files**, never in-process to Rust: `symbrain`
  (every page except Credentials), `symvault` (Credentials), `symoperate` and `symscope`
  (module sheets) and the JSONL audit log. There is no Keychain item, no URL scheme, no
  entitlements file, no login item, no menu bar item, no notification and no App Group in
  either Brain app (greps over `brain/Sources` for `Keychain`, `UNUserNotification`,
  `CFBundleURL`, `onOpenURL`, `MenuBarExtra`, `NSStatusItem`, `SMAppService`, `LSUIElement`:
  no match; `find brain/Sources -name '*.entitlements'`: none).
- `SymairaDaemonKit` is declared by `SymBrainCore`, `SymBrain` and the test target
  (`brain/project.yml:33,58,89`) but nothing imports it (`grep -rn DaemonKit brain/Sources brain/Tests`
  finds no match). It can be dropped when the target moves.
- The Desktop macOS app has **no in-app update check**: `UpdateInstaller` exists in
  `Sources/SymDeskCore/UpdateInstaller.swift:122` but its only caller is
  `Tests/SymDeskCoreTests/UpdateInstallerTests.swift:100`. The Brain app has one
  (`brain/Sources/SymBrainApp/SymBrainApp.swift:85-95`, `.../Settings/SettingsView.swift:94-140`).
- `ModelCatalog` exists only in Desktop (`Sources/SymDeskCore/ModelCatalog.swift:92`); Brain has
  no such type. The real clashes are in section 6.

## 1. Brain macOS app

### 1.1 Window, scenes, shell

| Item | Source | What it does | Notes |
| --- | --- | --- | --- |
| App entry | `SymBrainApp/SymBrainApp.swift:38-96` | One `WindowGroup("Symaira Brain", id: "main")` plus `SymairaSettingsScene` | window id `"main"` (`Shell/FocusedActions.swift:67`) equals Desktop's `DeskWindowID.main` on branch `umbau/d3b1-recording-in-app` (`Sources/SymDeskApp/Meet/AppLifecycle.swift:19`) |
| Window size | `SymBrainApp.swift:57,67-68` | `minWidth: 960, minHeight: 600`, `.contentMinSize`, default 1240x800 | Desktop: min 840x560 (`ContentView.swift:32`), default 1280x820 (`SymDeskApp.swift:84`) |
| Workspace shell | `Shell/BrainWorkspace.swift:16-31` | `SymairaWorkspace`, topography only behind Overview (`:19`) | same shell as Desktop (`ContentView.swift:67`) |
| Sidebar | `Shell/BrainWorkspace.swift:35-77` | product icon + "Symaira Brain", seven `SymairaNavigationButton`s, one `SymairaStatusLabel` (CLI reachability) | no area switcher |
| Destinations | `Shell/Destination.swift:9-48` | overview, harnesses, profiles, memory, skills, credentials, activity (seven; Settings absent by design) | ids used as `accessibilityIdentifier` `brain-nav-<id>` (`BrainWorkspace.swift:59`) |
| CLI status | `Shell/AppStatus.swift:9-60` | `symbrain version --json` probe in its own task; states checking/ready/missing/failed | |
| Client holder | `SymBrainApp.swift:10-26` | rebuilds `SymBrainClient` when the path override changes; `generation` re-keys every page (`BrainWorkspace.swift:95`) | |
| Menu commands | `SymBrainApp.swift:69-74`, `Shell/FocusedActions.swift:66-87` | `SymairaCommands` (⌘1-⌘7); **replaces** `.newItem`: ⌘N = page primary action, ⇧⌘N = New Window; ⌘R = Refresh (View menu) | ⌘N clashes with Desktop (`SymDeskApp.swift:104-108`, ⌘N = New Note) |
| Menu bar item | none | | Desktop (d3b1) adds a recording `MenuBarExtra`, opt-in (`meet.menuBarEnabled`) |
| Settings window | `SymBrainApp.swift:76-82`, `Settings/SettingsView.swift:16-163` | one page, 640 pt wide: Appearance, Connection, Updates, About | Desktop has four tabs (`UI/DeskSettingsView.swift`, `UI/DeskDestination.swift:100-122`) |

### 1.2 Pages and sheets (macOS)

Every page publishes ⌘R (`pageRefresh`) and, where listed, one primary action for ⌘N
(`pagePrimaryAction`). "CLI" = the `symbrain` binary through `SymBrainClient`
(`brain/Sources/SymBrainCore/SymBrainClient.swift`), `MemoryClient`, `SkillsClient`.

| Page / sheet | Source | Shows | Calls (verified) | Writes? | Primary action |
| --- | --- | --- | --- | --- | --- |
| Overview | `Pages/Overview/OverviewPage.swift:12-157`, `OverviewSections.swift:7-223` | attention notice (not initialized / config unreadable), four tiles (profiles, harnesses connected, external services, folders), External Services, Harnesses, Optional Modules, Configuration (three folders), Recent Activity (6 rows) | `symbrain version --json` + `symbrain doctor --json` (`SymBrainClient.swift:117,131`, `ViewModels.swift:44-45`), `AuditLogReader` (file read), `symbrain init` (`SymBrainClient.swift:103`, `OverviewPage.swift:106`), `FileManager.createDirectory` for the three folders (`OverviewPage.swift:116`) | init, create folders | Initialize Symaira Brain, only while not initialized (`OverviewPage.swift:53`) |
| Module sheet: Operate | `Modules/ModuleSheet.swift:24-75`, `Modules/OperateViewModel.swift` | config switch state, managed binary + provenance, profile exposure, Health, Version | `symbrain config get modules.operate` (`OperateViewModel.swift:132`), `symoperate doctor` (`:261`, takes a real screenshot and reads the frontmost app's accessibility tree), `symoperate version` (`:254`, **outbound GitHub request**), `symbrain setup --from-source <root> --modules <m> --json` (`:166`, argument order at `SymBrainCore/ModuleSourceBuild.swift:64-65`) | build from source | none; probes run only from buttons (`ModuleSheet.swift:9-10`) |
| Module sheet: Scope | `Modules/ModuleSheet.swift:77-119`, `Modules/ScopeViewModel.swift` | same structure plus Inventory counts | `symscope version --json` (`ScopeViewModel.swift:94`), `symscope scan` (`:100`, walks lsof, launchctl, docker) | build from source | none |
| Harnesses | `Pages/Harnesses/HarnessesPage.swift:13-183`, `HarnessRows.swift`, `HarnessPreviewSheet.swift` | MCP harness rows with status, profile, Install/Change Profile menu, instruction-only harnesses, Dry Run toggle, sync results | `symbrain doctor --json`, `profile list --json`, `install --harness H --profile P [--dry-run]` (`SymBrainClient.swift:203`), `uninstall --harness H [--dry-run]` (`:217`), `sync --json [--dry-run]` (`:245`) | rewrites harness configs and instruction files | Sync Harnesses (`HarnessesPage.swift:47`); live sync and install over an existing config are confirmed by alerts (`:71,83,95`) |
| Profiles | `Pages/Profiles/ProfilesPage.swift:12-200`, `NewProfileSheet.swift` | profile cards with per-server exposure, on-demand tool list | `profile list --json`, `profile show NAME --json`, `profile add NAME [--from T]`, `profile remove NAME --force` (`SymBrainClient.swift:145,159,173,189`) | profile files | New Profile |
| Memory | `Pages/Memory/MemoryPage.swift:13-191`, `MemorySections.swift`; sections Memories, Rules, Queries, Health (`MemoryPage.swift:14-23`) | sortable table + detail, search, scope filter, rules, query log, doctor text | `symbrain memory list/search --output json` (limit 1000/25), `memory set … --author gui:symbrain [--kind] [--staged]`, `memory delete ID`, `memory rules`, `memory query-log`, `symbrain doctor` (`MemoryClient.swift:48-135`) | memory store | New Memory |
| Skills | `Pages/Skills/SkillsPage.swift:14-208`, `SkillsSections.swift`; sections Library, Installs, Log, Health (`SkillsPage.swift:15-24`) | skill library, install status per harness target, operation log, doctor | `symbrain skills list/status/targets/log/doctor --output json`, `skills sync --output json [--dry-run] [--target T]` (`SkillsClient.swift:34-100`) | harness skill roots (sync confirmed by alert, `SkillsPage.swift:59`) | Sync Skills (Installs section only) |
| Activity | `Pages/Activity/ActivityPage.swift:12-132` | newest 500 audit entries, filters server/profile | reads `~/.local/share/symbrain/audit/*.jsonl` or `$SYMBRAIN_DATA_HOME/audit` (`SymBrainCore/AuditLog.swift:11-20`); no process | none | none |
| Credentials | `Pages/Credentials/CredentialsPage.swift:14-184`, `CredentialEntries.swift`, `CredentialRequests.swift`, `CredentialSheets.swift`; sections Entries, Requests, Import (`CredentialsPage.swift:15-25`) | availability states (checking / missing / failed / locked / ready), unlock form, entries table + detail, approval requests, intake import | `symvault version`, `unlock --check`, `unlock --ttl T` (passphrase **only on stdin**, `VaultClient.swift:119-131`), `lock`, `list/find --output json`, `add PATH --stdin-value [--type] [--stdin-totp-secret]`, `set … --stdin-value`, `delete PATH --yes` then `get` to verify absence (`:267-279`), `get PATH --output json` (**returns every secret field into the app process**, `:283-299`), password generation (`:254`), `approval list/decide` (`:301-312`), `doctor`, `intake … --dry-run --json`, `import review list`, `import promote` (`:421-454`) | vault entries | New Credential (Entries only, `CredentialsPage.swift:56,64`) |

Credentials behavior to preserve or change (section 3 of the contract): secrets are masked until
reveal (`CredentialEntries.swift:113-127,146-154`); a reveal fetches the whole entry with `symvault get`
(`ModuleViewModels.swift:823-847`) and discards it after 30 s (`:841`); copy of a revealed sensitive
field or a TOTP code goes through `ClipboardLifetimeController`, which marks the pasteboard
concealed and clears it after 30 s if still owned (`ModuleViewModels.swift:1100-1166`); the unlock
passphrase is cleared after every attempt (`:773`) and the footer says it is never stored
(`CredentialsPage.swift:143`). Delete uses a confirmation dialog with the verb (`:73-84`). The
page reads and writes no file apart from the chosen import files (`CredentialRequests.swift:191`).

### 1.3 Settings pane (macOS)

| Section | Source | Content | Persisted state |
| --- | --- | --- | --- |
| Appearance | `Settings/SettingsView.swift:31-36` | `SymairaAppearancePicker` | `@AppStorage("symbrain_appearance")` (`SymBrainApp.swift:35`) |
| Connection | `:54-84` | CLI status, CLI path text field, Use Auto-Detect, Apply Path | `@AppStorage("binaryPathOverride")` (`SymBrainApp.swift:30`) |
| Updates | `:94-140`, `SymBrainCore/ViewModels.swift:235-330` | Check on Launch switch, status, Check/Skip/Install/Relaunch | `com.symaira.brain.autoCheckEnabled` (CoreKit `AppUpdateChecker.swift:76-77`, prefix passed at `ViewModels.swift:249`), `com.symaira.brain.updateSkippedTag` (`SymBrainApp.swift:33`) |
| About | `:144-162` | app version, `symbrain` version, platform, JSON schema version | none |

### 1.4 Persisted settings, secrets, side effects

| Kind | Key / item | Defined at | Notes |
| --- | --- | --- | --- |
| UserDefaults, standard suite of `com.symaira.brain` | `binaryPathOverride` | `SymBrainApp.swift:30,41,48` | read in `init` before the scene |
| | `syncDryRun` (default true) | `SymBrainApp.swift:31`, `HarnessesPage.swift:16,30` | |
| | `symbrain_appearance` | `SymBrainApp.swift:35,42` | |
| | `com.symaira.brain.autoCheckEnabled` | CoreKit `AppUpdateChecker.swift:76` | default false (`defaults.bool`) |
| | `com.symaira.brain.updateSkippedTag` | `SymBrainApp.swift:33,90` | |
| SceneStorage | `brain.destination` | `BrainWorkspace.swift:11` | window state, not worth migrating |
| Keychain | none | | Brain never stores the vault passphrase |
| Files the app reads | audit dir (see Activity); config via CLI | | |
| Files the app writes | none of its own; three Brain folders on "Create Folder" (`OverviewPage.swift:116`); everything else through the CLI | | |
| Clipboard | concealed copy, 30 s expiry | `ModuleViewModels.swift:1100-1166` | |
| Update checker | `UpdateChecker(owner: "danieljustus", repo: "symaira-brain")` | `SymBrainApp.swift:89`, `ViewModels.swift:252`; asset `Symaira-Brain-<v>-macos.dmg` (`homebrew-tap/Casks/symbrain.rb`, `brain/.github/workflows/release.yml:520`) | installs through `UpdateApplier.applyBundle` (`ViewModels.swift:296`) and relaunches via `NSWorkspace` (`:307-312`) |
| Notifications | none | | |
| URL schemes, Handoff, Spotlight | none | `Info.plist` has no `CFBundleURLTypes` | |
| Entitlements / sandbox | none; signed with hardened runtime for release (`brain/.github/workflows/release.yml`, `OTHER_CODE_SIGN_FLAGS --options=runtime`) | `brain/project.yml:41-72` has no `CODE_SIGN_ENTITLEMENTS` | the app is not sandboxed, so it can launch any binary |
| Permissions the app itself needs | none | `Sources/SymBrainApp/Info.plist` has no usage strings | Accessibility and Screen Recording belong to `symoperate`'s own permission identity |
| Login items / helpers | none | | |
| Binary discovery | `SymBrainClient.swift:12-59`: user override, then `BinaryLocator(bundle: nil)` (**bundle deliberately skipped**), PATH, `~/.symaira/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, finally a source-relative dev fallback via `#filePath` | `symvault` uses the same list (`VaultClient.swift:34-59`) | `symoperate`/`symscope` through managed locations of the CLI |
| Environment | `SYMBRAIN_DATA_HOME` (`AuditLog.swift:14`); scheme env `SYMAIRA_EXTERNAL_RUNTIME_ROOT` (`brain/project.yml:135,149`), contract scheme `HOME`, `XDG_CONFIG_HOME`, `SYMBRAIN_TEST_BINARY` (`:164-166`) | | |

Targets and packaging: `SymBrainCore` (static library, macOS 14), `SymBrain` (`PRODUCT_NAME` "Symaira Brain",
`com.symaira.brain`, macOS 14, version 0.16.1), `SymBrainCoreTests`, `SymBrainMobile` (iOS 17)
(`brain/project.yml:20-124`). Distribution: cask `symbrain` installs "Symaira Brain.app" from the DMG
(`homebrew-tap/Casks/symbrain.rb`); the CLI is the separate formula `symbrain`.

## 2. Brain iOS app (`SymBrainMobile`, `com.symaira.brain.mobile`)

| Screen | Source | Shows | Calls / state |
| --- | --- | --- | --- |
| Tab view | `MobileRootView.swift:8-58` | three tabs Overview, Tools, Setup, each in a `NavigationStack`, topography on Overview only (`:40`) | none persisted |
| Overview | `:62-89` | read-only notice, State Cores (Vault, Memory, Skills), "How It Works" text | static copy |
| Tools | `:94-110` | `SymairaToolRegistry.active` rows with an MCP badge | `SymairaToolKit` (the only CoreKit dependency besides Theme, `brain/project.yml:106-110`) |
| Setup | `:114-173` | six steps with copy buttons (`brew install danieljustus/tap/symbrain`, `symbrain init`, `doctor`, `install --harness claude --profile personal`, `doctor`, restart) | `UIPasteboard.general.string = command` (`:164`) |
| App | `SymBrainMobileApp.swift:5-12` | follows system appearance | no `@AppStorage`, no settings screen, no Keychain, no network |

`Info.plist`: no URL types, no usage strings, `ITSAppUsesNonExemptEncryption=false`
(`brain/Sources/SymBrainMobile/Info.plist:25-26`). iOS 17 deployment (`brain/project.yml:119`).
It never talks to a Mac or to `symbrain`; it is purely informational.

## 3. Brain core library (`SymBrainCore`, 14 files, about 4 300 lines)

| File | Role | macOS-only? |
| --- | --- | --- |
| `SymBrainClient.swift`, `MemoryClient.swift`, `SkillsClient.swift`, `VaultClient.swift` | typed CLI clients (section 1.2) | `#if os(macOS)` |
| `Models.swift`, `ModuleModels.swift`, `SkillsModels.swift` | JSON models (`DoctorReport`, `HarnessStatus`, `ProfileSummary`, `MemoryRecord`, vault models, `JSONValue` …) | portable |
| `ViewModels.swift`, `ModuleViewModels.swift`, `ModuleViewModelBase.swift` | `@MainActor` view models incl. `VaultViewModel` (`ModuleViewModels.swift:333`), `SettingsViewModel` (`ViewModels.swift:235`), `SyncViewModel` (`:341`), clipboard controller | mixed |
| `AuditLog.swift`, `CLIErrorFormatter.swift`, `AppVersionInfo.swift`, `ModuleSourceBuild.swift` | helpers | |

Tests: `brain/Tests/SymBrainCoreTests` has 13 files, about 2 700 lines (`ModelTests`, `ModuleModelTests`,
`ModuleViewModelSkeletonTests` 870 lines, `SkillsModelTests`, `VaultIntake*Tests`, `SyncViewModelTests`,
`MemoryListPagingTests`, `CLIErrorFormatterTests`, `ModuleSourceBuildTests`, `AppVersionInfoTests`,
`SymairaToolRegistryTests`, `TestTemporaryDirectory`). The `SymBrainCoreContract` scheme
(`brain/project.yml:155-166`) runs them against a real `symbrain` binary with isolated `HOME`.
Brain has no UI tests for the app target (`SymBrain` scheme tests only `SymBrainCoreTests`, `:127-139`).

## 4. Desktop macOS app, shorter

| Item | Source | Notes |
| --- | --- | --- |
| Entry | `Sources/SymDeskApp/main.swift:6-14`, `SymDeskApp.swift:5-159` | `--version` short-circuit before SwiftUI; one `WindowGroup`; the content is `ContentView` only if a vault is configured, otherwise `OnboardingView` (`:22-31`) |
| Gate on the core | `ContentView.swift:26-29,40-61` | the workspace appears only when `core.isReady` (the `symdesk` CLI answered or a server connection works); otherwise "SymDesk Core Unavailable" |
| Destinations | `UI/DeskDestination.swift:9-60` | seven: overview "Dashboard", notes, library, inbox, meetings, knowledge, safetyNet; modes per destination in a section bar; ⌘1-⌘7 |
| Settings | `UI/DeskDestination.swift:100-122`, `UI/DeskSettingsView.swift:14-107` | tabs General, Rules, Search Index, Companion Tools; persisted tab `settings.selectedTab` |
| Sidebar status | `UI/ContentSidebarView.swift:68-90` | vault health from `symdesk doctor` |
| Binary discovery | `Sources/SymDeskCore/DeskCore.swift:976-981,1044-1056`, `CoreBinaryDiscovery.swift` | `BinaryLocator(bundle: Bundle.main)` with `~/.symaira/bin` prepended, strict search first, relaxed second; **the release does not bundle `symdesk`** (`.github/workflows/release.yml` only inspects `Contents/MacOS/SymDesk`; no copy of a CLI into the bundle) |
| Menu | `SymDeskApp.swift:85-150` | ⌘N New Note (replaces New Window on purpose, `:101-103`), ⇧⌘D daily note, Reveal Vault, ⌘K palette (also a local key monitor `Models/ContentViewModel.swift:669-678`), ⌥⌘P preview, ⌥⌘I inspector, ⌥⌘A AI dock |
| Drop target | `ContentView.swift:81` | **the whole workspace** accepts file drops (`.onDrop(of: [.fileURL])`) for ingest |
| Preferences | `symdesk.appearance` (`DeskSettingsView.swift:8`), `settings.selectedTab`, `isBlockMode`, `sidebarExpandedFolders`, `showDocumentThumbnails`, `dismissedVersionMismatchBanner`, `dismissedNotificationPermissionBanner`, `discoverExploredIDs` (greps over `Sources/SymDeskApp`, `SymDeskCore`) | d3b1 adds `meet.menuBarEnabled` (`Meet/AppLifecycle.swift:14`) |
| Keychain | `SymairaKeychain` for server tokens (`Sources/SymDeskCore/ServerConnection.swift`, `Sources/SymDeskMobile/MobileServerConnection.swift`) | |
| Notifications | `NotificationManager`, `UNUserNotificationCenter` (`NotificationCenterProviding.swift:15`), permission requested at launch (`SymDeskApp.swift:49`) | |
| Entitlements | only `com.apple.security.device.audio-input` (`SymDesk.entitlements:5`) | not sandboxed |
| Info.plist usage strings | local network, microphone, screen capture (`Sources/SymDeskApp/Info.plist:32-39`) | |
| Menu bar item | none at the foundation; d3b1 adds an opt-in recording `MenuBarExtra` (`SymDeskApp.swift:176`) | keeps the app alive after the last window closes |
| Update check | none wired (see section 0) | |
| macOS deployment | 15.0 (`project.yml:5,49`) | the cask still says `depends_on macos: :sonoma` (`homebrew-tap/Casks/symdesk-app.rb`) |
| Targets | `SymDeskCore` (static), `SymDesk` (`com.symaira.desktop`, `PRODUCT_NAME SymDesk`, 0.13.3), `SymDeskCoreTests`, `SymDeskAppTests`, `SymDeskMobile` + Share + Widget + `SymDeskMobileTests` (`project.yml:29-300`) | tracked `SymDesk.xcodeproj` is generated (CI runs `xcodegen generate`, `.github/workflows/ci.yml:754-758`) |

### Desktop iOS app

| Item | Source | Notes |
| --- | --- | --- |
| Tabs | `Sources/SymDeskMobile/MobileRootView.swift:192-210` | five: Overview, Notes, Documents, Ask, Settings; iOS shows at most five tabs before "More" |
| Settings | `MobileRootView.swift:936-` | vault location, appearance (`@AppStorage("appearance")`), choose vault, server connection |
| Entry / system hooks | `SymDeskMobileApp.swift:5-60` | `onOpenURL` for the `symdesk://` scheme (`Sources/SymDeskMobile/Info.plist:23-31`), Handoff `com.symaira.desktop.ios.open-note`, quick actions `…new-note`, `…scan` |
| App Group, extensions | `AppGroup.entitlements`, group `group.com.symaira.desktop.ios`; Share extension and Widget (`project.yml:205-250`) | |
| CoreKit | Theme, Keychain (`project.yml:183-188`); Brain mobile additionally needs ToolKit | |
| Deployment | iOS 18.0 (`project.yml:198`) | Brain mobile 17.0 |

## 5. Where things fit (summary)

- Brain's seven destinations map onto a new Agents area (six) and a Credentials area (one); see `navigation.md`.
- Brain's `Settings` content splits into Desktop's Settings tabs (`Agents`, plus Updates and About in General).
- The CLI-process model is already Desktop's model (`DeskCore` runs `symdesk`), so no in-process Rust linking is needed for A2.

## 6. Name clashes if both are linked into one target

Scan of top-level type declarations (`struct/class/enum/actor/protocol/typealias`, nested types excluded, `CodingKeys` excluded):

| Name | Brain | Desktop / other | Effect | Resolution (A2.1) |
| --- | --- | --- | --- | --- |
| `DoctorReport` | `brain/Sources/SymBrainCore/Models.swift:20` (public; 27 uses in 9 files and 2 tests) | `Sources/SymDeskCore/DeskCoreModels.swift:82` (public; 12 files) | ambiguous in any file importing both `SymBrainCore` and `SymDeskCore` | rename Brain's to `BrainDoctorReport` mechanically; keep `SymDeskCore.DoctorReport` |
| `JSONValue` | `ModuleModels.swift:16` (public) | `Sources/SymDeskCore/DeskCore.swift:221` (private), `meet/Sources/SymMeetCore/Contracts/JSONValue.swift:4` (public), `room/client/Sources/SymroomKit/Models.swift:48` (public) | ambiguous in a file that imports `SymBrainCore` and `SymMeetCore` or `SymroomKit` | rename Brain's to `BrainJSONValue`, or never import both in one file; the rename is safer |
| `FlowLayout` | `SymBrainApp/Shared/PageSupport.swift:184` (internal) | `Sources/SymDeskApp/UI/DocumentViewerView.swift:839` (internal) | **same module** once Brain pages join the `SymDesk` target: redeclaration error | rename Brain's to `BadgeFlowLayout` (or reuse Desktop's if the layouts are equal) |
| `MobileRootView` | `SymBrainMobile/MobileRootView.swift:8` | `Sources/SymDeskMobile/MobileRootView.swift:5` | only if the files share a module; the iOS plan copies content into a new view, not the file | n/a |
| `Destination` / `DeskDestination`, `PageAction`, `PageCommands`, `AppStatus`, `ClientHolder`, `PreferenceKey`, `Pasteboard`, `DetailRow`, `StatTile`, `CardSection`, `OutputBlock`, `CommandLineView`, `StatusTone` | internal to the Brain app | no clash by name | but `PageCommands` replaces `.newItem` (`FocusedActions.swift:74`) and so does Desktop (`SymDeskApp.swift:104`): a second replacement is a runtime conflict, not a compile error | fold into one command group (navigation.md section 5) |
| Module names | `SymBrainCore` | `SymDeskCore`, `SymMeetCore`, `SymroomFeature` | no clash | |
| Globals | `formatError`, `formatModuleTimestamp`, `parseModuleTimestamp`, `writeToPasteboard` | none found in Desktop | no clash | |
| `ModelCatalog` | not present in Brain | `SymDeskCore/ModelCatalog.swift:92` | none | |

d3b1 adds 16 top-level types under `Sources/SymDeskApp/Meet`; none collides with a Brain type (checked with the same scan).
Other runtime clashes: window id `"main"`, ⌘N, and the workspace-wide file drop (it would swallow files dropped on the Credentials area).
