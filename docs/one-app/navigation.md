# One app: navigation draft

Package A1, contract PB-2026-09-09 revision 8 section 10. Rules come from
`symaira-corekit/swift/GUIDELINES.md` (read completely; pin `0.23.0`, same in both apps:
`project.yml:17`, `brain/project.yml:17`) and the `symaira-gui` skill. Facts about code are in
`inventory.md`; the Brain feature to new place table is `parity.md`.

Status: **draft for review by Daniel.** Section 9 lists the decisions the draft needs.

## 1. Constraints that decide the shape

1. The sidebar has **3 to 7** top-level destinations (GUIDELINES section 2, line 1 of the screen card). Desktop already has seven
   (`Sources/SymDeskApp/UI/DeskDestination.swift:9`), Brain has seven (`brain/Sources/SymBrainApp/Shell/Destination.swift:9`).
   Putting them in one flat list gives 14 (13 with Credentials moved out of the Brain seven).
2. **Settings is never a destination** (SHELL-3, SHELL-7, anti-pattern list). The coordinator's four areas
   (Workspace, Agents, Credentials, Settings) therefore become three sidebar areas plus the native Settings window.
3. `SymairaWorkspace` is the only shell (SHELL-1); the sidebar holds navigation and **one** compact status line (SHELL-6).
4. Agent-facing areas appear only when a harness is detected or the user turns them on (contract section 10, Conditions).
5. No agent profile gains dictation, text insertion or a human administration privilege (same section). In the app this is
   a code boundary, see section 7.
6. `symdesk`, `symbrain`, MCP tool names, config and data directories and both Desktop bundle ids stay.
7. Desktop is **not localized** (no `.xcstrings`/`.lproj` in `Sources`; no `NSLocalizedString`/`String(localized:)` use),
   so COPY-1 applies: the UI is English. German copy is prepared in section 8 and ships only with a localization decision.

## 2. macOS structure (recommended: two levels, areas then destinations)

```
Sidebar (SymairaWorkspace navigation closure, one status line at the bottom)
  Area switcher (3 SymairaNavigationButtons; collapsed rail shows icons only)
    Workspace      always            ⌥⌘1
    Agents         if detected/on    ⌥⌘2
    Credentials    if vault found/on ⌥⌘3
  Destinations of the selected area (⌘1 to ⌘7 act on this list)
    Workspace (unchanged, seven):  Dashboard · Notes · Library · Inbox · Meetings · Knowledge · Safety Net
    Agents (six, from Brain):      Overview · Harnesses · Profiles · Memory · Skills · Activity
    Credentials (one):             Credentials (section bar: Entries · Requests · Import)
Settings (native window, ⌘,): General · Agents · Rules · Search Index · Companion Tools
```

- Every list is within 3 to 7; the area switcher has at most three entries. The Credentials area shows its single page directly
  and no destination list.
- Workspace destinations keep ids, titles, icons and ⌘1 to ⌘7 exactly as today; a user who never enables Agents sees the
  area switcher with two entries (Workspace, and Credentials only when a vault service is found) and otherwise the current UI.
  With neither Agents nor Credentials visible the switcher is **not drawn** and the sidebar is pixel-identical to today.
- Brain's Credentials page leaves the Agents list: the credential service is human-facing and independent of any harness
  (contract section 3), so it is its own area. Brain's Overview becomes Agents ▸ Overview.
- Brain's optional modules (Operate, Scope; Browse is new there) stay on Agents ▸ Overview as the "Capabilities" section,
  as today (`OverviewSections.swift:106-130`), keeping the sidebar within seven.
- Icons: reuse Brain's unchanged (`Destination.swift:32-42`): overview `.dashboard`, harnesses `.terminal`, profiles `.shieldCheck`, memory
  `.productBrain`, skills `.library`, activity `.history`; credentials `.productVault`. `.dashboard` and `.library` also appear in the Workspace list
  (`DeskDestination.swift:27,30`); that is acceptable because the two lists are never on screen together, and every list keeps its own icons distinct.
  Area icons: `.productDesk`, `.productBrain` (also Memory's icon, in a different list), `.productVault`; all three exist (`ContentSidebarView.swift`,
  `BrainWorkspace.swift:38`, `Destination.swift:39`).
- State persistence: `@SceneStorage("desk.area")` and `@SceneStorage("desk.destination.<area>")`. The Brain key
  `brain.destination` (`BrainWorkspace.swift:11`) is dropped (window state only).
- Topography only behind Workspace ▸ Dashboard and Agents ▸ Overview (`topography:` is nil elsewhere, SHELL-8, MOTION-1),
  as both apps do today (`ContentView.swift:70`, `BrainWorkspace.swift:19`).
- Window: Desktop's minimum 840 x 560 (`ContentView.swift:32`) wins over Brain's 960 x 600 (`SymBrainApp.swift:57`); the Brain
  pages already fit the 840 pt minimum because the workspace itself enforces it (SHELL-4).
- Independence of areas: the Workspace is gated on the `symdesk` core and on a configured vault
  (`SymDeskApp.swift:22-31`, `ContentView.swift:26-29`). Agents and Credentials must **not** wait for either, otherwise a user who
  only wants Brain sees "SymDesk Core Unavailable". See decision D3.

### 2.1 Alternative (not recommended): flat list

Nine destinations in one list (7 + Agents + Credentials) fit exactly into ⌘1 to ⌘9 but break the "3 to 7" rule, put Agents' six
pages behind one destination with a six-way section bar (FORM-5 allows at most four segments in a `SymairaSegmentedControl`) or
add six more destinations. Choose it only if Daniel prefers the rule exception over a second navigation level.

## 3. The rule and mechanism: when is the Agents area visible?

**Rule.** `Agents` is visible iff `agents.areaMode == on` or (`agents.areaMode == automatic` and a harness was detected).
`agents.areaMode` is `automatic` (default), `on` or `off`; `off` is an extra user control beyond the contract and hides the
area even when a harness is present. The Credentials area uses the same rule with `credentials.areaMode`, where "detected" means
the `symvault` binary is found (a file check; no process) — decision D4.

**How detection works today in Brain (verified, and why it is not enough).**
- The data comes from `symbrain doctor --json`: `SymBrainClient.doctor()` runs `["doctor", "--json"]`
  (`brain/Sources/SymBrainCore/SymBrainClient.swift:131-139`) and decodes `harnesses: [HarnessStatus]` with `configFound`,
  `configParsed`, `supportsMcpInstall`, `installed`, `profile` (`Models.swift:85-98`).
- The Rust side builds one `HarnessCheck` for **every harness in the static registry**
  (`brain/rust/symbrain-cli/src/doctor_core.rs:120-123`); `config_found` is true only when the harness config file could be read
  (`:187`; an unreadable or missing file returns earlier, `:175-186`), `installed` only when it contains a `symbrain` server entry (`:226`). The registry lists Claude Code, Claude
  Desktop, Cursor, OpenCode, Codex CLI, Antigravity (MCP) and AGENTS.md, Hermes, OpenClaw (instructions only)
  (`brain/rust/symbrain-harness/src/registry.rs:282-375`).
- The Brain app does **not** hide anything on detection. Harnesses page lists every MCP harness and shows "No Harnesses
  Detected" only if the list is empty (`HarnessesPage.swift:143-148`), which the static registry makes practically impossible.
  So no usable "harness detected" signal exists in Swift today; the rule above defines one on top of `configFound`.

**Mechanism.**
1. `AgentsProbe` (new, in the Desktop app target) runs `symbrain doctor --json` through the existing `BrainClient`
   (`SymBrainClient` after A2.1) with a bounded timeout (10 s proposed). Detected = any `harnesses[].configFound == true`
   (harnesses without MCP install support have their path cleared by the CLI and never count, `doctor_core.rs:170-174`; read-only YAML harnesses, `spec.format == "yaml"` at `:156`, are still read and can count).
2. It runs in its own task owned by the app model, never in a view's `.task`, so a window rebuild during launch cannot cancel it
   into a false negative (the pitfall `AppStatus.swift:20-22` already documents), at launch, on app activation if the last result
   is older than one hour, and on "Check Again" in Settings ▸ Agents.
3. The result is cached in `agents.detected` (Bool) and `agents.detectedAt` (Date), so the first frame is correct without waiting
   for the process and works when `symbrain` is missing (result: not detected, **no error surface in the Workspace**).
4. Hysteresis: if detection flips to false while the user is inside Agents, the area stays until they leave it; the sidebar never
   removes the page under the pointer.
5. "Turn on": Settings ▸ Agents has a switch row "Show Agents Area" (`SymairaFormRow` + `.toggleStyle(.symairaSwitch)`, label
   given by `.accessibilityLabel`, per the skill pitfall) bound to `agents.areaMode`, plus a command palette entry. When the area
   is hidden and `symbrain` is missing, the same Settings tab shows the install hint instead of an error.
6. No harness profile, MCP tool or CLI flag is touched by showing or hiding the area. It is presentation state only.

## 4. Screen cards (GUIDELINES section 2)

Cards are for new or changed top-level screens. Unchanged Workspace destinations keep theirs.
Primary action = the single `.symairaButtonStyle(.primary)` (NN-4); the card text is from the Brain card comment unless noted.

### 4.1 Sidebar and area switcher (changed)

1. Destination: shell. 2. Job: choose an area, then a destination; no action. 3. Data: area visibility from
`agents.areaMode`/`agents.detected` and `credentials.areaMode`; status line per area (Workspace: vault health from `symdesk doctor`,
today `ContentSidebarView.swift:68-90`; Agents: `symbrain` reachability, today `AppStatus.swift:9-60`; Credentials: vault service
locked/unlocked). 4. States: status line shows checking/ready/missing/failed with text plus tone (STATE-4); hidden areas are
absent, not disabled. 5. Density: sidebar. 6. Platform: macOS; keys `desk.area`, `desk.destination.*`, `agents.areaMode`,
`credentials.areaMode`.

### 4.2 Agents ▸ Overview (from Brain Overview)

1. Destination: Agents (1 of 6). 2. Job: see whether the gateway is healthy and what needs attention first; primary action
"Initialize Symaira Brain" only while not initialized (`OverviewPage.swift:53`). 3. Data: `symbrain version --json` and
`symbrain doctor --json` (live, on open and ⌘R), the local audit log, `symbrain config get modules.<m>` and the module probes on
demand (`inventory.md` 1.2). 4. States: running health checks, CLI not found with the searched locations
(`OverviewPage.swift:142`), doctor error with Retry, not initialized, config unreadable. 5. Density: dashboard
(`PageWidth.dashboard` 1080). 6. Platform: macOS; no keys.
Change: "Optional Modules" becomes "Capabilities" with Browse added as a row (display only in A2: state, version, provenance; enable
stays the shown command `symbrain config set modules.<m> true`, `OperateViewModel.swift:312`, until the built-in release exists).

### 4.3 Agents ▸ Harnesses

1. Destination: Agents (2 of 6). 2. Job: keep harnesses in sync; primary "Sync Harnesses" (Dry Run default on).
3. Data: `doctor --json`, `profile list --json`, `sync --json` on demand, `install`/`uninstall` on demand. 4. States: loading,
no harness detected (message names Claude Code, Codex, Cursor), doctor error with Retry, inline sync error; live sync and
overwriting installs confirmed with the verb (`HarnessesPage.swift:71-100`). 5. Density: rows in cards. 6. Platform: macOS; key
`syncDryRun` (migrated, section 8 of `module-plan.md`).

### 4.4 Agents ▸ Profiles

1. Destination: Agents (3 of 6). 2. Job: create or inspect an exposure profile; primary "New Profile".
3. Data: `profile list`, `profile show`. 4. States: loading profiles, none (title, message, action), CLI error with Retry; delete
confirmed with "Delete Profile". 5. Density: prose column of cards. 6. Platform: macOS; none.

### 4.5 Agents ▸ Memory

1. Destination: Agents (4 of 6). 2. Job: find, inspect and add memories; primary "New Memory". 3. Data: `symbrain memory …`
(list/search, rules, query-log) and `symbrain doctor`. 4. States: opening the store, CLI not found, store error with Retry, no
memories / no match; delete confirmed. 5. Density: sortable table plus detail column; sections Memories, Rules, Queries, Health.
6. Platform: macOS; none. Note: stays the agent-memory view; Desktop documents are never mixed into it (contract section 4).

### 4.6 Agents ▸ Skills

1. Destination: Agents (5 of 6). 2. Job: see which skills exist and whether every harness has the current version; primary "Sync
Skills" (Installs section; confirmed). 3. Data: `symbrain skills list|status|targets|log|doctor`, `skills sync`. 4. States:
connecting, CLI not found, error with Retry, empty library / no match / no installs. 5. Density: sortable tables with detail.
6. Platform: macOS; none.

### 4.7 Agents ▸ Activity

1. Destination: Agents (6 of 6). 2. Job: find what an agent called, through which profile, and whether it worked; no primary
action. 3. Data: JSONL audit log, newest 500 matching entries (`AuditLog.swift:11-20`), no process. 4. States: reading the log, no
activity, no match. 5. Density: sortable table. 6. Platform: macOS; none.

### 4.8 Credentials (new area; from Brain Credentials, reshaped for contract section 3 and section 10)

1. Destination: Credentials area (single page, section bar Entries · Requests · Import). 2. Job: find, create and maintain
credentials in the separate credential service; primary "New Credential" (Entries only). 3. Data: the **separate `symvault`
process** only (status, list/find, create, edit, delete, generate, approvals, intake import); no key, store or crypto in the app.
4. States: connecting, `symvault` not installed (install command), locked (unlock form), error with Retry, no entries / no match;
approval pending/denied/expired for protected operations. 5. Density: sortable table with a 320 pt detail column
(`CredentialEntries.swift:30-33`). 6. Platform: macOS workspace; keys `credentials.areaMode`; **no secret is ever persisted**.

Operations and approval (the app renders untrusted content: Markdown preview `UI/DocumentViewerView.swift:371`, AI chat
`UI/ChatTranscript.swift:157`, OCR text; so "show a credential only after a per-operation approval by the credential service"
applies to this area):

| Operation | Needs per-operation approval by `symvault`? | Notes |
| --- | --- | --- |
| Unlock / lock / session TTL | no (authenticates the human; Credential unlock is never a global Symaira unlock, section 3) | passphrase only on stdin, cleared after each attempt (`VaultClient.swift:119-131`, `ModuleViewModels.swift:773`); never stored, never logged |
| List, search, metadata (path, title, type, field count, usage hint, auto-rotate) | no | `symvault list/find --output json` returns metadata only (`CredentialEntries.swift:113-127`) |
| Create / edit (typed by the user in `SecureField`) / delete | no for the typed value; delete keeps its confirmation dialog | edit must not prefill secret fields: today `EditCredentialSheet` is filled from a revealed `get` (`ModuleViewModels.swift:828-830`), so edit needs a metadata-only read or an approved read |
| Generate password | decision for A4 | the generated value should go straight into the entry without display; if it must be shown, it is a reveal |
| **Reveal a secret field, copy a secret field, show or copy a TOTP code** | **yes, per operation** | today: `symvault get PATH --output json` puts all secrets into the app process and masks them for 30 s (`ModuleViewModels.swift:823-847`). Target: the service approves one named field for one operation and returns a one-shot value or a copy handle; no approval, no value |
| Agent request review (approve/deny pending requests) | decided by the human in the review step (`CredentialRequests.swift:71-90`); service stays authoritative | the human GUI privilege must not exist in any agent profile (section 7) |
| Import review / promote | no secret displayed | `symvault intake … --dry-run --json`, review, `import promote` |
| Backup, export, recovery, vault initialization | **not in the Brain page today**: `VaultClient.swift` has no init, export or recover command | part of the section 3 retirement gate inventory; A4 accounts for each as in scope or explicitly out of scope |

Never shown, never stored, never copied into search/index/memory/telemetry/audit (contract section 4): the master passphrase
after entry, any master key or recovery material, TOTP seeds (only a code, and only after approval), secret values in error text or
logs, secret values in the AI dock context or the command palette. The clipboard keeps the existing concealed 30 s expiry
(`ModuleViewModels.swift:1127-1166`). **Prerequisite not found:** the symvault docs I read (`symaira-vault/docs/approval-cli.md`,
`agent-integration.md`) describe approval of *agent* requests by the running MCP server's queue; I found no documented
human-reveal approval contract at symvault `3ae37916`. A4 therefore depends on a symvault-side deliverable (D2).

### 4.9 Settings ▸ Agents (new tab)

1. Destination: Settings window, tab "Agents" (tab ids are persisted under `settings.selectedTab`, `DeskSettingsView.swift:15`).
2. Job: connect the app to `symbrain` and decide visibility; no primary action (switches apply immediately; "Apply Path" is secondary as in
`SettingsView.swift:78`). 3. Data: `symbrain version --json`, the detection probe, binary path override. 4. States: CLI status
(checking/connected/not found/not responding), path field with "Auto-detect" placeholder, probe result "Detected: Claude Code, Codex…"
or "No harness found". 5. Density: form sections: Visibility (area mode for Agents and Credentials), Connection (CLI Status, CLI
Path, Use Auto-Detect), Credentials service (found or not, path). 6. Platform: macOS; keys `agents.areaMode`, `credentials.areaMode`,
`brain.binaryPathOverride` (migrated from `binaryPathOverride`).

### 4.10 Settings ▸ General additions (Updates, About)

1. Destination: Settings ▸ General. 2. Job: keep one app up to date and show what is installed. 3. Data: GitHub releases of
`danieljustus/symaira-desktop` through `SymairaUpdateCheck` (today Brain checks `symaira-brain`, `SymBrainApp.swift:89`), `symbrain`/`symdesk`
versions. 4. States: checking, up to date, available (Skip / Install), installing with progress, relaunch, error; Homebrew-managed installs
show a note instead of Install (CoreKit `InstallMethod`). 5. Density: form. 6. Platform: macOS; keys `com.symaira.desktop.autoCheckEnabled`,
`com.symaira.desktop.updateSkippedTag` (new, migrated from the Brain ones). Appearance already exists
(`symdesk.appearance`) and absorbs Brain's `symbrain_appearance`.

## 5. Commands and shortcuts (macOS)

- ⌘1 to ⌘7: `SymairaCommands(destinations:selection:)` fed with the **selected area's** destinations (SHELL-9). ⌥⌘1/2/3 switch areas
  (digits are free in both apps; verified against the shortcut lists in `Sources/SymDeskApp` and `brain/Sources`).
- ⌘N: today Desktop = New Note (`SymDeskApp.swift:104-108`), Brain = the page's primary action and ⇧⌘N = New Window
  (`FocusedActions.swift:74-80`). One command group replaces `.newItem` once: Workspace keeps New Note and ⇧⌘D; Agents and
  Credentials publish their primary action through the existing `focusedSceneValue` mechanism (`FocusedActions.swift:20-60`); ⌘N
  runs the focused page's action and falls back to New Note. ⇧⌘N New Window is kept only if the d3b1 lifecycle (`DeskWindowID.main`)
  can open a second window safely (D6).
- ⌘R refresh (`FocusedActions.swift:81-85`) is added app-wide; Desktop uses no ⌘R today.
- The workspace-wide file drop (`ContentView.swift:81`) moves from the shared shell to the Workspace area, otherwise a file dropped on
  Credentials would start an ingest.
- The local ⌘K key monitor (`ContentViewModel.swift:669-678`) only matches ⌘K and passes everything else through, so it does not
  intercept typing in the unlock field; it still must not be installed while the Credentials area has focus.

## 6. iOS structure (Desktop iOS app, `com.symaira.desktop.ios`)

Today five tabs: Overview, Notes, Documents, Ask, Settings (`Sources/SymDeskMobile/MobileRootView.swift:192-210`). A sixth tab would collapse into "More",
so the Brain overview does **not** become a tab.

- New row in Settings: "Agents" (a `NavigationLink`, not a tab), shown only when `agents.areaMode == on` (iOS has no `symbrain` and no harness
  configs, so there is no detection; default off). Settings is the only iOS surface that changes.
- Agents screen content (copy of `SymBrainMobile` pages, static): About (State Cores, How It Works; `MobileRootView.swift:62-89`
  of Brain), Tools (`SymairaToolRegistry.active`, `:94-110`), Setup on your Mac (six steps with copy buttons, `:114-173`). The read-only
  notice stays: "Manage profiles, harnesses and credentials in Symaira Desktop on your Mac."
- Needs `SymairaToolKit` added to the iOS target (`project.yml:183-188` has Theme and Keychain only); Brain mobile already compiles it
  for iOS (`brain/project.yml:106-110`).
- No Credentials on iOS (the Brain iOS app has none; no `symvault` process on iOS).
- Screen card: 1. Destination: Settings ▸ Agents (push). 2. Job: understand Brain and set it up on a Mac; no primary action beyond copy
  buttons (secondary). 3. Data: static text + tool registry. 4. States: none loading; empty is impossible (static). 5. Density: prose
  column. 6. Platform: iOS; key `agents.areaMode` (`@AppStorage`, standard suite; not the App Group).
- iOS floor rises from 17.0 to 18.0 (`project.yml:198` vs `brain/project.yml:119`); see `parity.md` loss list.
- `symdesk://` scheme, Handoff, Share extension and widget are untouched.

## 7. Agent-facing boundary inside the app (enforced by tests in A2)

- No agent-profile or MCP change comes with any of this. `symbrain` and `symdesk` MCP tool lists stay byte-equal (snapshot test per CLI).
- Files under `Sources/SymDeskApp/Agents/` and `.../Credentials/` must not import `SymDictationCore`, `SymMeetCapture`, `SymMeetCore`,
  `SymMeetParakeet`, `SymMeetWhisperKit` (the app target links them, `project.yml:79-87`, for recording and dictation) and must not
  call text-insertion APIs. A source-grep test enforces it (the same style as other repo guards).
- The Agents area calls only the `symbrain` CLI, the audit log reader and the module workers; it never calls `symdesk`, so a harness
  cannot reach a human-only action through Desktop.
- Credentials calls only `symvault`; it never goes through `symbrain` (Brain's MCP profile can expose vault tools to agents, the GUI path is separate).

## 8. Copy (English ships; German prepared)

| Key | English | German (not shipped; Desktop has no localization) |
| --- | --- | --- |
| Area: Workspace | Workspace | Arbeitsbereich |
| Area: Agents | Agents | Agenten |
| Area: Credentials | Credentials | Zugangsdaten |
| Settings window / tab | Settings · Agents | Einstellungen · Agenten |
| Agents ▸ Overview | Overview | Übersicht |
| Harnesses | Harnesses | Agenten-Anbindungen |
| Profiles | Profiles | Profile |
| Memory | Memory | Gedächtnis |
| Skills | Skills | Skills |
| Activity | Activity | Aktivität |
| Credentials sections | Entries · Requests · Import | Einträge · Anfragen · Import |
| Visibility row | Show Agents Area | Agenten-Bereich anzeigen |
| Visibility footer | Agents appear automatically when a supported harness is found on this Mac. | Agenten erscheinen automatisch, sobald ein unterstütztes Harness auf diesem Mac gefunden wird. |
| Mode values | Automatic · Always Show · Hide | Automatisch · Immer anzeigen · Ausblenden |
| Probe result | Detected: %@ / No harness found | Gefunden: %@ / Kein Harness gefunden |
| CLI missing (empty state) | The Agents CLI Is Not Installed | Die Agents-CLI ist nicht installiert |
| Reveal needs approval | Approve this in Symaira Vault to show the value. | Bestätige dies in Symaira Vault, um den Wert anzuzeigen. |
| Reveal button | Request Approval to Reveal | Freigabe zum Anzeigen anfordern |
| Approval waiting | Waiting for approval… | Warte auf Freigabe… |
| Approval denied | Not shown. The vault did not approve this request. | Nicht angezeigt. Der Tresor hat die Anfrage nicht freigegeben. |
| iOS read-only notice | Manage profiles, harnesses and credentials in Symaira Desktop on your Mac. | Verwalte Profile, Harnesses und Zugangsdaten in Symaira Desktop auf deinem Mac. |

Copy rules applied: Title Case for destinations and buttons, sentence case for messages, "…" for ongoing work, no "OK" (COPY-1 to
COPY-6). A caution: shared AppKit components localize themselves to the system language (skill note, AppKit 0.18.0+), so on a German system
the shared parts already appear German beside English product text. That mixed state exists in Desktop today; this plan does not add to it.

## 9. Decisions needed (details in the return message)

- **D1** Two-level navigation (area switcher) versus flat nine destinations. Recommended: two-level.
- **D2** Credentials: reveal/copy/TOTP stay disabled in the Desktop area until symvault ships a per-operation approval contract. Recommended.
- **D3** Brain-only users: Agents and Credentials usable without a configured vault and without the `symdesk` core ("Continue Without a Vault"). Recommended: yes.
- **D4** Credentials area visible only when a vault service is found or turned on. Recommended: yes.
- **D5** macOS 15 and iOS 18 as the floors of the one app. Recommended: accept.
- **D6** Keep ⇧⌘N New Window. Recommended: keep if the lifecycle allows, otherwise drop.

## 10. Review notes

`python3 -I symaira-corekit/swift/scripts/gui-review.py` on both source roots reports no error or warn, so the move starts clean.
The manual checklist (GUIDELINES section 13) applies to the new code, not to the moved pages; the pages keep the cards in their
header comments, which this file extends. Not run: any build, appearance or Reduce Motion check; this package writes documents only.
