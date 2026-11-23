# One app: module plan for A2 to A5

Package A1, contract PB-2026-09-09 revision 8 section 10 (step 3: Brain's administration interface becomes an area of the
Desktop app). This plan is the least-risk route; it changes no code. Facts are from `inventory.md`; the target UI is in
`navigation.md`; the feature list is `parity.md`. Paths are relative to the repository root.

## 1. Starting point and what it allows

- The worktree holds both apps and both XcodeGen specs. Both pin CoreKit exactly `0.23.0` (`project.yml:17`, `brain/project.yml:17`).
- Every CoreKit product Brain's Swift code imports is already linked by the Desktop app: Brain imports `SymairaTheme`,
  `SymairaCLIRunner`, `SymairaToolKit`, `SymairaUpdateCheck` (grep over `brain/Sources`); Desktop's `SymDesk` target lists the same four
  (`project.yml:65-77`). `SymairaDaemonKit` is declared but unused in Brain (`brain/project.yml:33,58,89`; no import) and is not carried over.
  So **no pin change and no new CoreKit product** for the macOS app. The iOS target needs `SymairaToolKit` added (`project.yml:183-188`
  has Theme and Keychain); Brain mobile already compiles it for iOS (`brain/project.yml:106-110`). CoreKit has a `v0.23.1` tag; it is not
  needed and a bump stays out of this stage.
- The imported `brain/.github/workflows/*` do not run (GitHub reads only the repository root `.github`), so Brain.app is currently released
  only from the `symaira-brain` repository (cask `symbrain` points there, `homebrew-tap/Casks/symbrain.rb`). Moving page sources inside this repository therefore
  does not remove a shipped artifact; archiving the Brain repository and the cask change stay maintainer decisions (contract, gates).
- `d3b1` (`umbau/d3b1-recording-in-app`) edits `Sources/SymDeskApp/SymDeskApp.swift`, `UI/DeskSettingsView.swift`, `UI/MeetingsView.swift` and adds
  `Sources/SymDeskApp/Meet/` (git diff stat against the foundation: 8 files, `project.yml` untouched). **A2.2 touches the first two files; land it after
  d3b1 is merged or rebase onto it** (conflict-prone regions: the `.commands` block and the General settings page).

## 2. Target and module structure in the Desktop XcodeGen project

| Target | Type / platform | Sources | Dependencies | Decision |
| --- | --- | --- | --- | --- |
| `SymBrainCore` | `library.static`, macOS 15 | `brain/Sources/SymBrainCore` **referenced in place** until A5, then `git mv` to `Sources/SymBrainCore` | CoreKit Theme, CLIRunner, ToolKit, UpdateCheck | same shape as `SymDeskCore` (`project.yml:29-51`); no UI, no new public API beyond two renames |
| `SymBrainCoreTests` | `bundle.unit-test`, macOS 15 | `brain/Tests/SymBrainCoreTests` in place, moved in A5 | `SymBrainCore` + the four products | 13 files, about 2 700 lines; added to the `SymDesk` scheme tests (`project.yml:277-281`) so `ci.yml:770` runs them; the `SymBrainCoreContract` scheme (real `symbrain`, isolated `HOME`, `brain/project.yml:155-166`) moves into the root spec unchanged |
| `SymDesk` (app) | application, macOS 15 | `Sources/SymDeskApp` plus **moved** page files under `Sources/SymDeskApp/Agents/` and `Sources/SymDeskApp/Credentials/` | adds `SymBrainCore` | page views are moved (`git mv`, history follows), not referenced in place |
| `SymDeskMobile` | application, iOS 18 | adds `Sources/SymDeskMobile/MobileAgentsView.swift` | adds CoreKit `SymairaToolKit` | A3; no `SymBrainCore` on iOS (it is macOS-only: `#if os(macOS)` in the clients) |

Why Core in place and pages moved:
- Core needs only two mechanical renames and a project entry; leaving the files where they are keeps the diff of A2.1 tiny and keeps `brain/` history
  readable until A5 moves it once.
- The pages need real edits for the new host (the `Destination` binding, `PreferenceKey`, `FlowLayout`, the command group, the `ClientHolder`
  source), so sharing the same files between two hosts would need host-neutral splits for a host that is being retired and that cannot be released from this repository.
  A direct move is simpler and reviewable with `git diff -M`.
- Rejected alternative: a new static `SymBrainUI` framework with `public` page views. It needs a public API for about 25 views and view models, adds an access-control
  diff larger than the move, and buys nothing while the pages have a single host.

Name clashes to fix in A2.1 (details in `inventory.md` section 6): `DoctorReport` to `BrainDoctorReport` (27 occurrences, 9 source files, 2 test files);
`JSONValue` to `BrainJSONValue` (12 occurrences); in A2.3 `FlowLayout` to `BadgeFlowLayout`. A compile guard goes in `SymDeskAppTests`: one file that
`import SymBrainCore`, `import SymDeskCore` and `import SymMeetCore` and references the unqualified names; it fails to compile if a clash returns.

## 3. How the app finds the `symbrain` binary

**Today.**
- Brain app: `SymBrainClient` builds `BinaryLocator(bundle: nil, userOverride:, extraDirectories: [~/.symaira/bin, /opt/homebrew/bin, /usr/local/bin])`
  (`brain/Sources/SymBrainCore/SymBrainClient.swift:16-33`), searches with `allowUnverified: true` (`:47`) so Homebrew's group-writable prefix is accepted, then a
  source-relative dev fallback through `#filePath` (`:50-57`). `bundle: nil` means the app bundle is **never** searched. `symvault` uses the same recipe
  (`VaultClient.swift:34-59`). The user override key is `binaryPathOverride` (`SymBrainApp.swift:30`).
- Desktop app: `BinaryLocator(bundle: Bundle.main)` with `~/.symaira/bin` prepended, strict search first, relaxed second (`Sources/SymDeskCore/DeskCore.swift:976-987`,
  `CoreBinaryDiscovery.swift`). CoreKit order: override, `Contents/Resources/<name>`, executable directory, `PATH`, extra directories
  (`symaira-corekit/swift/Sources/SymairaToolKit/BinaryLocator.swift:41-48,139-189`). The release does **not** embed `symdesk`: `.github/workflows/release.yml` only inspects
  `Contents/MacOS/SymDesk`.

**A2 (no packaging change).** Keep Brain's list and order and change one argument: `bundle: Bundle.main` instead of `nil`, and the override key becomes
`brain.binaryPathOverride`. With nothing in the bundle the result is identical to today; the day the built-in release embeds `symbrain` in `Contents/Resources`
(contract section 10, step 1; a release-engineering package, not A2) the app prefers it without code changes. Remove the `#filePath` dev fallback (its directory is
meaningless in the new target) and fix `binarySearchDiagnostic` (`SymBrainClient.swift:65-93`) to list the bundle location first. `symvault` stays a separate process
found on `PATH`/Homebrew/`~/.symaira/bin`; it is never bundled (contract: no credential cryptography in the unified product).

**After built-in delivery (not A2).** Bundled `symbrain`, `symdesk` and the worker helpers (`symoperate`, `symscope`, `symbrowse`) live inside the app, signed with its
identity, with no installer or cask of their own; Homebrew formulas remain for CLI-only users; a version/schema handshake compares the bundled and any `PATH` copy and reports
mismatches (contract section 8). `symbrain` already returns `schemaVersion` in `version --json` (`Models.swift`, shown at `SettingsView.swift:155`); Desktop already enforces its
own via `requireSchemaVersion(1, …)` (`DeskCore.swift:1061`). A2.2 adds a non-blocking mismatch notice in the Agents status line.

## 4. One-time migration of settings and data (A5)

Brain GUI state is tiny: five `UserDefaults` keys in the standard domain of `com.symaira.brain` and one `SceneStorage` key. It has no Keychain item, no files of its own
(inventory section 1.4). The cask's `zap` lists `~/Library/Application Support/Symaira Brain` (`homebrew-tap/Casks/symbrain.rb`) but no code writes there
(grep for `applicationSupport`, `Application Support`, `homeDirectoryForCurrentUser` over `brain/Sources` finds only the audit path).

| Brain key (domain `com.symaira.brain`) | Desktop key (domain `com.symaira.desktop`) | Rule |
| --- | --- | --- |
| `binaryPathOverride` | `brain.binaryPathOverride` | copy only if the path still points at an executable file; otherwise drop and record it in the migration notice |
| `syncDryRun` | `brain.syncDryRun` | copy only `true`; a stored `false` (live sync) is **not** carried over, the new app starts in dry-run and says so once (least privilege, contract section 7) |
| `symbrain_appearance` | `symdesk.appearance` | copy only if Desktop's key is unset (Desktop wins) |
| `com.symaira.brain.autoCheckEnabled` | `com.symaira.desktop.autoCheckEnabled` | copy; CoreKit forms the key as `<prefix>.autoCheckEnabled` (`AppUpdateChecker.swift:76-77`) |
| `com.symaira.brain.updateSkippedTag` | none | drop: a skipped Brain tag means nothing for Desktop releases |
| SceneStorage `brain.destination` | none | window state, not migrated |

Mechanics: `enum BrainSettingsMigration` (new, `Sources/SymDeskApp/Shell/`), run before the first scene is built. Read the foreign domain with
`CFPreferencesCopyAppValue(key, "com.symaira.brain")` (the app is not sandboxed: no entitlements except audio input, `SymDesk.entitlements:5`), write with `UserDefaults.standard`,
guard with `brain.migration.v1` (a `Date`), **copy never move** so the old app keeps working and the way back is deleting the marker. Inject the reader so the unit test needs no
real plist. Do not touch `symbrain` config, data or audit directories (retained by contract). The migration never overwrites a key the user already set in Desktop.

Cask `symbrain` (A5): replace the app payload by a stub that tells users to install `symdesk-app` (`homebrew-tap/Casks/symdesk-app.rb`); candidate mechanisms are a
`caveats` message plus Homebrew's `deprecate!`/`replacement_cask` (I did not verify which exist in the installed Homebrew; check before writing). The CLI formula `symbrain` is unaffected.
Existing `Symaira Brain.app` installs are never deleted by the update; two different bundle ids cannot conflict. The tap change is a maintainer decision and is gated on the published Desktop release (contract section 10, gates).

**Status (A5a-1, implemented on `umbau/a5a1-settings-migration`, local).** `BrainSettingsMigration` and the notice are in; rows, tests and the two deviations from the table above are in `parity.md` (section "Settings migration"). Deviations: the Brain app built from this repository since A2.4 stores Dry Run as `brain.syncDryRun`, so both `syncDryRun` and `brain.syncDryRun` are read (any stored `false` wins); `brain.syncProjectDirectory` (new in A2.4, no Brain equivalent) is not migrated. The cask stub, the removal of the Brain app targets and the final `git mv` stay with A5a.

## 5. Update check retargeting

- Brain: `UpdateChecker(owner: "danieljustus", repo: "symaira-brain")` (`SymBrainApp.swift:89`) with prefs under `com.symaira.brain`, installing through
  `UpdateApplier(progress:)` with **defaults** (`ViewModels.swift:288`): `checkInstallMethod: false`, `cosignConfig: nil` (`symaira-corekit/swift/Sources/SymairaUpdateCheck/UpdateApplier.swift:91-93`),
  i.e. it will overwrite a Homebrew-managed app and trusts a checksum from `checksums.txt` only.
- Desktop: no in-app update path is wired. `UpdateInstaller` exists with stronger checks (translocation guard, writable location, code signature, Team ID match, rollback on a
  failed swap: `Sources/SymDeskCore/UpdateInstaller.swift:3-14,131`) but only tests call it.
- Contract section 7: never overwrite a Homebrew-managed install; verify publisher, signature and checksum (a checksum alone is not publisher trust).
- **Plan:** use `AppUpdateChecker`/`UpdateChecker(owner: "danieljustus", repo: "symaira-desktop")` for checking and skipping (prefix `com.symaira.desktop`), and Desktop's `UpdateInstaller` for
  installing, with `expectedTeamIdentifier` set to the release signing team; refuse Install with an explanatory note when the install came from Homebrew (`InstallMethod`).
  Do **not** port Brain's default `UpdateApplier()` call. Asset to match: `Symaira-Desktop-<v>-macos.dmg` containing `SymDesk.app` (`Casks/symdesk-app.rb`).
  Unverified: how to read the team id at runtime and whether `UpdateInstaller` consumes the DMG or needs a ZIP; settle this in A2.5 with a fixture, not by assumption.

## 6. Test targets to move or add

| Test | From | To | When |
| --- | --- | --- | --- |
| 13 `SymBrainCoreTests` files (list in `inventory.md` section 3) | `brain/Tests/SymBrainCoreTests` | `SymBrainCoreTests` in the root spec, in place; moved by `git mv` in A5 | A2.1 |
| Contract scheme `SymBrainCoreContract` | `brain/project.yml:155-166` | root `project.yml` schemes | A2.1 |
| `SymairaToolRegistryTests` (22 lines, ToolKit only) | inside `SymBrainCoreTests` | stays; also runs for iOS ToolKit linkage through a simulator build | A2.1 / A3 |
| Visibility table: mode x detected x binary missing x flip while inside the area | new | `Tests/SymDeskAppTests/AgentsVisibilityTests.swift` | A2.2 |
| Command merge: ⌘N falls back to New Note; ⌘R; ⌘1 to ⌘7 follow the area | new | `Tests/SymDeskAppTests/AreaCommandsTests.swift` (extend `MenuCommandNotificationsTests.swift`) | A2.2 |
| Boundary guard: no `SymDictationCore`/`SymMeetCapture`/`SymMeetCore`/`SymMeetParakeet`/`SymMeetWhisperKit` import and no text-insertion API under `Sources/SymDeskApp/Agents` and `.../Credentials`; MCP tool lists byte-equal | new | `Tests/SymDeskAppTests/AgentBoundaryTests.swift` (source grep + snapshot) | A2.2 |
| Settings migration | new | `Tests/SymDeskAppTests/BrainSettingsMigrationTests.swift` | A5 |
| Page states against a stub `symbrain` script | Brain has no app-target tests (`brain/project.yml:127-139` tests only core) | `Tests/SymDeskAppTests/AgentsPagesTests.swift` using `SymBrainClient(userOverride:)` | A2.3 and A2.4 |

## 7. iOS plan (A3)

- Add the row "Agents" to `MobileSettingsView` (`Sources/SymDeskMobile/MobileRootView.swift:936-`), shown only when `agents.areaMode == on` (`@AppStorage`, standard suite).
- New `Sources/SymDeskMobile/MobileAgentsView.swift` with the three Brain sections (copy of `brain/Sources/SymBrainMobile/MobileRootView.swift:62-173`, strict concurrency complete as
  in the target, `project.yml:201`). Add `SymairaToolKit` to `SymDeskMobile` (`project.yml:183-188`).
- Remove after the Desktop iOS release is published and verified: target `SymBrainMobile`, `brain/Sources/SymBrainMobile`, bundle `com.symaira.brain.mobile` and its TestFlight record (maintainer
  decision). `brain#409` is closed as obsolete by the coordinator's decision; I could not read its text offline.
- Raises the floor for Brain iOS users from iOS 17 to 18 (loss item I6 in `parity.md`).
- Acceptance: simulator build (`generic/platform=iOS Simulator`), `gui-review` on `Sources/SymDeskMobile` unchanged (0 error, 0 warn, 5 info), tab count still five, the Agents row absent by default,
  both appearances, Dynamic Type at the largest size, VoiceOver label on each copy button, 44 pt targets.

## 8. A4 in one paragraph (credential interface)

Move `VaultClient`, `VaultViewModel`, the pages under `brain/Sources/SymBrainApp/Pages/Credentials` into `Sources/SymDeskApp/Credentials` (client and view model may stay in
`SymBrainCore` for the first cut). The area talks to `symvault` only. Gate: per-operation approval by the credential service for reveal, copy and TOTP (`navigation.md` 4.8); **blocked
by a symvault deliverable** (D2) that I did not find documented. Until then the area ships metadata-only plus create/edit/delete/unlock/requests/import, and the existing Vault app remains supported
for reveal (contract section 3). Required before shipping: the section 3 retirement-gate inventory (initialization, backup/export, recovery, grants are absent from Brain's page), a test that
no secret value reaches logs, error text, the AI dock context or the command palette, and removal of the workspace-wide file drop from this area.

## 9. A2 slicing (five sequential packages)

Each package: one branch, one PR, local gate first (`xcodegen generate`, `xcodebuild test -scheme SymDesk` through the repository's own build route, `gui-review` on changed roots).
Not run in A1: any build.

### A2.1 Core module and clash fixes

- Scope: `project.yml` (targets `SymBrainCore`, `SymBrainCoreTests`, scheme `SymBrainCoreContract`, `SymDesk` scheme test list, `SymDesk` depends on `SymBrainCore`); generated
  `SymDesk.xcodeproj` (tracked, regenerate); `brain/Sources/SymBrainCore/*` (renames, `bundle: Bundle.main`, drop dev fallback and DaemonKit use), `brain/Tests/SymBrainCoreTests/*` (rename follow-up);
  `Tests/SymDeskAppTests/ModuleLinkageTests.swift` (compile guard).
- Acceptance: `xcodegen generate` is idempotent; `SymBrainCoreTests` pass (13 files) on macOS 15; `SymDeskCoreTests`/`SymDeskAppTests` unchanged and green; the compile guard builds; `scripts/check-corekit-pins.sh`
  (exists at the root and in `brain/scripts`) passes with `0.23.0` everywhere; the `SymBrainCoreContract` scheme passes with a real `symbrain` when `SYMBRAIN_CONTRACT_BINARY` is set; no UI change at all.

### A2.2 Shell: areas, visibility, connection, commands

- Scope: new `Sources/SymDeskApp/Shell/{DeskArea.swift, AreaSwitcher.swift, AgentsProbe.swift, BrainConnection.swift, AppStatus.swift (moved from brain), BrainSettingsKeys.swift}`;
  edits to `ContentSidebarView.swift`, `ContentView.swift` (area switch, startup gate relaxed per D3, file drop scoped to Workspace), `SymDeskApp.swift` (one command group), `UI/DeskDestination.swift` (Settings tab `agents`),
  `UI/DeskSettingsView.swift` (Agents tab with Visibility and Connection only). No Brain pages yet; the Agents area shows a "No Content Yet" empty state behind a debug flag, never in release.
- Acceptance: with `agents.areaMode=automatic` and no `symbrain` the sidebar is identical to today (destination ids and ⌘1 to ⌘7 snapshot); detection table tests green; a probe cancelled by a window rebuild does not flip the state;
  Workspace shows no error for a missing `symbrain`; ⌘N creates a note in Workspace; AX tree shows each area button with a label; `gui-review` Desktop root stays 0 error/0 warn; `AgentBoundaryTests` green.
- Depends on: d3b1 merged (or rebased).

### A2.3 Read-mostly pages: Overview, Activity, Memory, Skills (+ capability sheets)

**Status:** implemented on `umbau/a23-agents-pages` (local); the area is available in release builds under the A2.2 visibility rules. Details, states and the Brain-app approach are in `screens.md` sections 1, 2 and 6; row status is `parity.md` section 5.

- Scope: `git mv` of `brain/Sources/SymBrainApp/{Pages/Overview,Pages/Activity,Pages/Memory,Pages/Skills,Modules,Shared}` to `Sources/SymDeskApp/Agents/…`; edits: `OverviewPage` takes
  `openActivity: () -> Void` instead of `Binding<Destination>` (`OverviewSections.swift:165`), `FlowLayout` to `BadgeFlowLayout`, `PageAction` and `pageRefresh/pagePrimaryAction` become the shared page-action helpers,
  copy "Symaira Brain" to "Agents" where it names the area; `Sources/SymDeskApp/Agents/AgentsArea.swift`.
- Acceptance: each page shows loading, empty, error and unreachable states against a stub `symbrain` (`AgentsPagesTests`); Operate doctor and Scope scan run only from their buttons (no process at open);
  Scope-disabled state starts no probe; `gui-review` no new findings; the moved files pass `git diff -M` as renames with small edits.

### A2.4 Write pages: Harnesses, Profiles

**Status:** implemented on `umbau/a24-write-pages` (local). Details, confirmation table and the sync-directory finding are in `screens.md` section 7; row status is `parity.md` section 5. The old Brain app (retired in A5a) compiles the moved pages in place from `Agents/Pages` and now stores Dry Run under `brain.syncDryRun`.

- Scope: `git mv` of `Pages/Harnesses` and `Pages/Profiles`; the `brain.syncDryRun` key; confirmation dialogs unchanged.
- Acceptance: dry run on by default and after a migration; live sync, install over an existing config and uninstall each need their alert with the verb in the button; sync never runs on open; stub-script tests assert the exact argv
  (`install --harness H --profile P`, `sync --json --dry-run`, `profile remove NAME --force`) as in `SymBrainClient.swift:173-256`.

### A2.5 Settings: Agents tab complete, Updates, About

**Status:** implemented on `umbau/a25-settings-updates` (local). The three unverified items of section 5 are settled; the evidence is below.

- **Release asset.** `.github/workflows/release.yml` ("Package release assets") uploads both `SymDesk-<v>.zip` (`ditto -c -k --sequesterRsrc --keepParent SymDesk.app`, after notarization and stapling of the app) and `Symaira-Desktop-<v>-macos.dmg`. `UpdateInstaller` extracts with `ditto -x -k`, so the in-app update uses the ZIP; no DMG handling was written. The DMG stays for the cask and for people. A release without the ZIP (for instance if the unified release workflow drops it) refuses Install with a pointer to the release page. A test builds a release-shaped ZIP with `ditto` and installs it into a temporary Applications folder.
- **Team ID.** Only in the secrets (`CERTIFICATE_P12`); the repository documents it only as evidence text (`docs/rust-port/results/dist003-v0.13.2-readback.md`: Developer ID Application, Daniel Justus). The app therefore reads its own Team ID at runtime from its code signature (Security framework, `CodeSignature.teamIdentifier`) and passes it as `expectedTeamIdentifier`. An unsigned or ad-hoc build has none, so Install is refused ("no publisher to compare against"); the installer's "nil means skip the check" path is never reachable from the app. Because `TeamIdentifier` is only the certificate's OU text, `UpdateInstaller` now also requires `anchor apple generic and certificate leaf[subject.OU] = "<TEAM>"` (a chain to Apple's root) after the Team ID comparison.
- **Homebrew.** A cask copies the app into `/Applications`, so CoreKit's path-based `InstallMethod` calls it a direct download. The app also treats a non-empty `Caskroom/symdesk-app` receipt folder as Homebrew-managed, looked up in `/opt/homebrew`, `/usr/local`, `$HOMEBREW_PREFIX` when set and the per-user prefixes `~/homebrew`, `~/.homebrew`, `~/Homebrew`; an app whose path contains a `Caskroom` component is Homebrew's as well (A2.5-fix). **Residual (documented, tested as such):** a cask installed under another custom prefix, launched from Finder (no `HOMEBREW_PREFIX` in a GUI launch), into an ordinary `/Applications` copy leaves nothing that can be read without running `brew`, which is not an acceptable runtime dependency when brew is absent; that installation is not detected and Install stays offered.
- **Trust chain of the in-app install (A2.5-fix I1-I3).** (1) `UpdateInstaller` downloads `SymDesk-<v>.zip` and the release's `checksums.txt` (same release directory over https, after the policy's trusted-URL check), copies the ZIP into a private 0700 staging folder and requires its SHA-256 to equal the one exact line `<sha256>  SymDesk-<v>.zip` (missing, duplicate or malformed lines refuse). `release.yml` adds the ZIP and DMG lines to the signed `checksums.txt` in `release-macos-app` (`package.py add-app-checksums`, signed again with the keyless release.yml identity, re-uploaded with `.sig`/`.pem`, read back); `package.py verify-set` accepts those two lines and nothing else besides the nine archives. (2) The ZIP's central directory is judged before extraction (no absolute or `..` names, exactly one top-level `.app`, no top-level link; `__MACOSX` allowed). (3) After `ditto`, the tree must hold exactly that app, with no special file and no symbolic link that leaves it. (4) The app's `CFBundleIdentifier` must be `com.symaira.desktop` and `CFBundleShortVersionString` the release version; `codesign --verify --strict --deep`, the Team ID of the running app, the Apple-anchored requirement and `spctl --assess --type execute` must pass on the exact staged URL that is moved. (5) After the two moves the same checks run again on the install location before anything is deleted; failure rolls back. (6) The new app is started through `NSWorkspace.openApplication` and must still be alive after 1.5 s; only then is the backup deleted and the old app quit through the normal `terminate` path. A launch failure keeps the backup and rolls back. A failed rollback is reported with the backup's path; the UI never says "restored" unless the previous app is verifiably back. **Residual:** the two moves are not one atomic rename, and the ZIP itself carries no separate cosign signature (the signed `checksums.txt` and the notarized, Apple-anchored app signature carry the trust); a crash between the moves leaves the old app only as `SymDesk.app.backup`. The checksum and signed manifest come from the same GitHub release as the ZIP: an attacker who can replace release assets can replace both, which is why the Apple-anchored publisher check is kept in front of the swap.
- **Split.** `SymBrainCore` no longer contains update code; `SettingsViewModel` keeps only the version call. The update half moved unchanged into the old Brain app target (`BrainUpdateViewModel`), which keeps Brain's defaults until A5a removes it.
- **Boundary.** The update and About code lives in `Sources/SymDeskApp/Updates/` (Workspace side, may name `SymDeskCore`); the `symbrain` side of About and the compatibility notice live in `Shell/` and reach the General page only as a closure (`AgentBoundaryTests` still holds).
- **Not done.** The M2 offer "Initialize Agents" in Settings ▸ Agents, and the "Credentials service" rows of `navigation.md` 4.9 (A4).

- Scope: `Sources/SymDeskApp/UI/DeskSettingsView.swift` (General: Updates, About; Agents tab: Connection already present), update wiring (section 5), `SymBrainCore/ViewModels.swift` `SettingsViewModel` split so the Brain update code is not duplicated.
- Acceptance: a fixture release JSON drives available/skip/up-to-date; Install is refused for a Homebrew-managed app; the installer verifies the Team ID (fixture); the About block shows app, `symdesk` and `symbrain` versions and the schema version.

After A2.5: A3 (iOS) and A4 (credentials) can run in parallel with each other; A5 (migration, cask stub, removal of `brain` app targets and `brain/SymBrain.xcodeproj`, the final `git mv` of Core and tests) comes last
and only after the Desktop release that contains the area is published and verified (contract gates: upgrade without data loss, documented way back).

## 10. Risks to watch

- `Sources/SymDeskApp` is one module: `internal` names from moved pages meet more than 150 Desktop type names (152 unique names in `Sources/SymDeskApp` in the scan); the scan found only `FlowLayout`, but the check must be repeated after d3b1 lands (16 new types).
- The `SymDesk` scheme builds the whole app for every Core test run; keep `SymBrainCoreTests` runnable from the `SymBrainCore` scheme alone for fast loops.
- Brain's `SyncViewModel.syncWorkingDirectory` is `FileManager.default.currentDirectoryPath` (`ViewModels.swift:362`, shown in the live-sync alert at `HarnessesPage.swift:96`): the working directory of a Finder-launched
  app is not the user's project. **Resolved in A2.4, corrected in A2.4-fix:** the CLI resolves its instruction targets against `--project` (default: its cwd, `sync_cli.rs:118,238`); the app passes `--project <the folder the user chose>`. There is no home-folder default (withdrawn in A2.4-fix I1), and with no chosen folder nothing runs. **Still open (blocked on CoreKit):** the child inherits the app's working directory, so the skills half of a sync reads `.symskills.toml` from there (`screens.md` section 7, "Open: the child's working directory").
- `SymDeskApp.main` has a `--version` short-circuit (`main.swift:6-12`); keep it, `release.yml:269` depends on it.
