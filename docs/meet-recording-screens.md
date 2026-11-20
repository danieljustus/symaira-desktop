# Meet recording and dictation screens

Screen cards (GUIDELINES.md section 2) for the in-app recording flow (package
D3b-1) and in-app dictation (package D3b-2). CoreKit pin 0.23.0; only
components that exist there are used.

## Meetings (changed)

1. **Destination:** sidebar, Meetings (unchanged).
2. **Job:** record a meeting, then review it. The one primary action is
   **Record Meeting**; it only reveals the recording panel and starts nothing.
   While the panel is open, its current step holds the primary action instead
   (Review Consent, Confirm and Start Recording, Stop and Save).
3. **Data:** imported meeting notes and `meeting available` recordings (via
   `symdesk`, seconds stale, refreshed on opening the screen and with the
   refresh button); recorder state from the in-process `MeetingRecorder`;
   recordings are written to the Meet store (`$XDG_DATA_HOME/symmeet`, default
   `~/.local/share/symmeet`). `symdesk meeting available` lists only recordings
   whose transcription job has completed, so a freshly saved recording is
   **not** in the import list until the in-app transcription (next card) has
   finished; it shows under **Recordings** meanwhile. The named hook is
   `MeetingRecorder.onRecordingStored`, wired to `MeetingProcessor` by
   `RecordingHost`. When a job finishes, the screen reloads both lists.
4. **States:**
   - Loading: "Loading meetings…" (`SymairaLoadingState`) in the list area
     only, until both the imported list and the import list have arrived; it
     never covers the header, a notice or the recording panel.
   - Empty: "No Meetings Yet" - "Press Record Meeting to capture one.
     Recordings are transcribed on this Mac and then offered here for import."
     Shown only after both lists have loaded with nothing listed, no unreadable
     file, no import error, no recording waiting for transcription and no open
     panel. The next action is the primary
     button in the header.
   - Error: library load failure caption in the header; unreadable meeting
     files in "Needs Attention" with Reveal and Skip; import error below the
     list; recorder failure as a critical `SymairaNotice` with Dismiss.
   - Unreachable: when `symdesk meeting available` fails, the reason replaces
     the import list (not "No new meetings").
   - Recorder: permission gate, purpose, consent, starting, recording, paused,
     stopping, failed, saved (see the panel states below).
   - Leftover: a warning notice "Unsaved Recording Found" above the panel when
     a hidden `.recording-<id>` (capture staging) or `.finalize-<id>` (meeting
     assembly) folder from an earlier session or a failed save exists, with
     **Show in Finder** and dismiss. Nothing is deleted, moved or imported.
5. **Density:** library lane 320-420 pt wide, panel inside the lane above the
   list; list rows; review pane unchanged.
6. **Platform:** macOS only. Preference keys: none new on this screen
   (`meet.menuBarEnabled` is set in Settings).

### Recording panel states

| State | Content | Primary action |
|---|---|---|
| permission required | Microphone and Screen Recording rows, each with its own Allow button; Open Privacy Settings, Check Again, Cancel | none (permission buttons are secondary) |
| purpose entry | purpose field (focused on appearing), caption saying it is required | Review Consent (disabled while empty, caption says why) |
| consent | the entered purpose (read-only), consent text, Cancel | Confirm and Start Recording |
| starting / stopping | spinner with words | none |
| recording | red dot, "Recording", elapsed time, Pause; a warning notice when the last Pause failed (the recording keeps running) | Stop and Save |
| paused | warning dot, "Paused", elapsed time, Resume; a warning notice when the last Resume failed (still paused) | Stop and Save |
| failed | critical notice with the cause and, when audio was kept, its folder; Dismiss | none |
| saved | positive notice: saved on this Mac, transcribed on this Mac too (right away when the speech model is installed, otherwise on Transcribe in the list), then offered for import; Reveal in Finder, Dismiss | none |

A pause or resume that fails never ends the capture: the item stays in the
menu bar, quitting still asks, and Stop and Save still works. A failed save
leaves the audio in the hidden staging folder named in the notice; no
half-written meeting folder is ever visible.

## Menu bar item (new)

1. **Destination:** `MenuBarExtra` (window style) with the label: microphone
   mark when idle, record mark plus elapsed time while recording, pause mark
   while paused. Present while a recording is active or paused, while dictation
   is enabled (`dictation.enabled`), or while Settings > General > "Show
   recording controls in the menu bar" is on (`meet.menuBarEnabled`, default
   off).
2. **Job:** control a recording and see or switch dictation without the main
   window: the same panel as the Meetings screen, the dictation section below
   it, plus **Open Symaira Desktop**.
3. **Data:** the in-process `MeetingRecorder` and `DictationService` only.
4. **States:** the panel states above; permission gate and failures appear in
   the item itself. No loading/empty states (nothing is fetched). The idle item
   shows the purpose entry. Dictation section states: see "Dictation in the
   menu bar item" below.
5. **Density:** fixed 320 pt wide panel.
6. **Platform:** macOS only. Preference keys `meet.menuBarEnabled`,
   `dictation.enabled`.

## Meetings: transcription (new, D3c-app)

Screen card (GUIDELINES.md section 2) for the processing step that follows a
stored recording. Written before the UI code. CoreKit pin 0.23.0; only
`SymairaTheme` components that exist there.

1. **Destination:** sidebar, Meetings (unchanged); one new list section,
   **Recordings**, between "Needs Attention"/"Meetings" and "Import Existing
   SymMeet Meeting", and one status row at the top of the menu bar item (only
   while a job exists).
2. **Job:** get a stored recording to a transcript so it can be imported. The
   screen's one primary action is still **Record Meeting**; every row action
   here is secondary (**Transcribe**, **Cancel**, **Try Again**). Transcription
   runs automatically after a recording is stored, but only when the speech
   model is already on this Mac; otherwise the row waits for **Transcribe**, and
   that press is the user's consent to download the model.
3. **Data:** the Meet store (`<data>/symmeet/meetings/<id>/manifest.json`, read
   through `SymMeetCore.MeetingStore`); a recording is listed while its
   manifest has no completed transcription job. Job state, progress and errors
   come from the in-process `MeetingProcessor`; the speech model is the same
   catalog entry and cache `symmeet` uses (`tiny`, `~/.cache/symmeet/models`).
   A finished job writes exactly the artifacts `symmeet` writes; the recording
   then shows up in the import list (`symdesk meeting available`) and the
   Recordings row goes away. Importing stays a user action.
4. **States:**
   - Waiting, model installed: "Not transcribed yet." - **Transcribe**.
   - Waiting, model missing: "Needs the speech model (about 75 MB). It is
     downloaded when you press Transcribe." - **Transcribe**.
   - Waiting, another job running: "Another recording is being transcribed." -
     Transcribe disabled.
   - Downloading: "Downloading the speech model…" with a determinate
     `ProgressView` and its percentage - **Cancel**.
   - Running: "Preparing…", "Transcribing…" or "Saving…" with a determinate
     `ProgressView` and its percentage - **Cancel**.
   - Stopping: "Stopping…", no actions.
   - Failed: critical `SymairaNotice` "Transcription Failed" with the cause,
     "The recording is still on this Mac." - **Try Again**. A cancelled job
     returns to Waiting without an error notice.
   - Loading / empty / unreachable: the list's existing states; the empty state
     shows only when no recording is waiting. A store that cannot be read shows
     no Recordings section (the import list reports its own error).
5. **Density:** list rows in the 320-420 pt lane: title line, one caption or
   progress line, one button; the menu bar status row is one line plus a bar in
   the 320 pt panel.
6. **Platform:** macOS only. No new preference keys and no new settings: model
   and language are the `symmeet` defaults (`tiny`, language detected).

Behaviour outside the card:

- One job at a time; a second recording stored meanwhile waits for **Transcribe**.
- No MCP tool, CLI command, URL, intent, script or notification starts a job:
  the processor's entry points are called only from the Meetings screen, the
  menu bar status row and the recorder's stored hook
  (`MeetingProcessingIsolationTests`; `RecordingIsolationTests` guards the
  recorder side).
- Quit while a job runs: "Stop processing and quit?" with **Stop and Quit** /
  **Cancel** and a one-sentence consequence; Stop requests cancellation and
  waits (bounded, 30 s) for a safe stop. A job does not keep the menu bar item
  or the app alive by itself, and a cancelled job is not resumed at the next
  launch: the recording shows **Transcribe** again. When a recording is active
  too, the recording dialog's message also names the running transcription,
  because the same **Stop and Quit** stops both.
- Processing reads the saved audio files only; it never opens the microphone.
- **Stop and Cancel always reach the pipeline.** A stop that lands while the job
  is still starting (manifest load, duration probe, lock) is kept by
  `TranscriptionPipeline.transcribeRecording`, checked before each track reaches
  the engine, and the job ends `cancelled`. The processor sends the request again
  with every progress event while a stop is pending. Tests:
  `RecordingTranscriptionTests` (pipeline) and `MeetingProcessorTests` (a stop at
  40 yield counts and 29 delays from none up to ~12 ms, and the quit stop).
- **Where a running job is visible (M-8).** GUIDELINES has no rule for background
  status; the card applies STATE-7/ACTION-7 (progress where the result appears,
  cancelable) and A11Y-2 (status as text). The job is shown in the **Recordings
  row** (Meetings), in the **menu bar item's status row** while that item exists,
  and otherwise (menu bar item off, no window or another destination open) as a
  **Dock badge**: the percent, or "…" while unknown. No window opens, no
  notification is posted, nothing takes focus. Cancel is in the row and the menu
  bar item; the Dock badge is status only. The badge shows whenever the menu bar
  item is absent, including while the Meetings window is open.
- **Dock badge owner (re-review N-2, product decision).** The Dock tile has one
  badge and two writers: the review count (`NotificationManager`, through
  `setBadgeCount`) and the running job (`dockTile.badgeLabel`). Both go through
  one owner, `DockBadgeArbiter` (`Sources/SymDeskApp/Meet/DockBadge.swift`), and
  neither clears or overwrites the other. Priority: the review count. The job's
  label shows only while no review count is set; a count that arrives during a
  job takes the badge. When the job ends, the badge shows the review count again
  if one is set; otherwise it clears the job's own label and nothing else. A job
  that takes over a count the badge showed clears that count first (re-review
  I-1), so the count the arbiter wrote never outlives its display. Before the
  review queue has reported a count, a job's label writes no count, so nothing is
  wiped at launch; the first report is always written, zero included, which
  clears a count an earlier launch left behind (re-review I-2). The launch reads
  the notification authorization before its first refresh (re-review R-1), and a
  refresh without permission still writes zero through the arbiter, so the count
  is cleared at launch without a vault event. An authorized launch whose queue read
  fails (no vault during onboarding, or a read error) zeroes it too (re-review I-A);
  an ordinary refresh that fails keeps the count it had. Whether the system keeps
  the badge count across a relaunch is not verified on this system; the zero is
  written in every authorization state and on a failed launch read, as the
  conservative path. Count writes reach
  the notification center one at a time, in the order they were sent (re-review
  M-2). The label is re-evaluated when the activity, the recorder's active state
  or the two menu bar preferences change. Quit: the badge goes with the process;
  a quit during processing asks first and stops the job (see the quit flow).
  Tests: `DockBadgeTests` (policy and arbiter with fake writers, feed with
  subjects).
- **VoiceOver (M-3).** The row buttons keep their visible verb and carry a label
  naming the recording ("Transcribe recording from Nov 19, 2026 at 5:12 PM", "Try
  again to transcribe …", "Cancel transcription of …"); the menu bar button reads
  "Cancel transcription".
- **Model checks (M-4).** The Meetings screen, every refresh and the automatic-start
  decision only look for the model (presence, no hashing). The SHA-256 check runs
  once per job, at its start; the engine then loads the model without hashing it
  again (`WhisperKitEngine(verified:modelStore:)`, which loads only from the root
  the record hashed). Catalog entries carry no upstream hash (`expectedSHA256` is
  nil), so the verified record proves the payload is unchanged since it was
  installed, not that it matches upstream (re-review M-B).
- **Progress bar (M-9).** `ProcessingProgress` uses `SymairaProgressStyle`
  unchanged: since CoreKit 0.22.0 the empty track is a `raised` groove with a `line`
  outline, so 0 % no longer reads as full in dark appearance (corekit#476). Pin
  0.23.0. Not checked in a running build (no app launch in this package).

Known limits (accepted, not changed here):

- **M-5** If `PostRecordingPipeline.run` fails after the job succeeded, the error is
  only logged. The transcript is complete and importable; the meeting just has no
  `pipeline_state.json`, the same as running `symmeet transcribe` without a later
  `symmeet process`.
- **M-6** `manifest.language` is the language detected on the first track only; each
  track detects its language separately.
- **M-7** `segments.raw.jsonl` is grouped by track, not ordered by time. The import
  and the renderers sort chronologically; `SpeakerAlignment` requires segments
  sorted by start time, so a future diarization step must sort first.

## Dictation in the menu bar item (new, D3b-2)

1. **Destination:** the lower section of the menu bar item, under a divider.
2. **Job:** show whether dictation works and let the user turn it off. Turning
   it **on** opens Settings (General), where the confirmation and the permission
   flow live; the menu bar item never requests a permission and never enables
   dictation itself.
3. **Data:** `DictationService.status` and `DictationSettings` (hotkey).
4. **States:**

   | Status | Status label (tone) | Buttons |
   |---|---|---|
   | off | Off (neutral) | Enable Dictation… (opens Settings) |
   | microphone permission needed | Microphone permission needed (warning) | Open Settings, Turn Off Dictation |
   | accessibility permission needed | Accessibility permission needed (warning) | Open Settings, Turn Off Dictation |
   | preparing the model | Preparing speech model (informative) | Turn Off Dictation |
   | ready | Ready (positive) plus "Hold Fn / Globe key to speak. Tap it twice for hands-free. Esc cancels." | Turn Off Dictation |
   | failed | Speech model failed (critical) | Try Again (re-runs the model load, no prompt), Turn Off Dictation |

5. **Density:** inside the 320 pt panel, title row with status label, optional
   caption, one button row.
6. **Platform:** macOS only.

## Settings > General > Dictation (new, D3b-2)

1. **Destination:** `DeskSettingsView`, General page, a `SymairaFormSection`
   "Dictation" next to "Recording" (before "Vault"). At the top of the page,
   above everything, the old-agent notice when it applies (below).
2. **Job:** switch dictation on or off and set it up. The one primary action is
   **Allow Microphone** / **Allow Accessibility** while a permission is
   missing; the enable switch itself opens a confirmation dialog first
   (`confirmationDialog`, primary **Enable Dictation**, **Cancel**; GUIDELINES
   ACTION-3, and ACTION-6 rules out a sheet for a single switch). After the
   Meet agent's settings were carried over with dictation on there, a
   dismissible `SymairaNotice` above the switch says so, with **Turn On
   Dictation…**, which opens the same dialog.
3. **Data:** `DictationSettings` (UserDefaults keys `dictation.enabled`,
   `dictation.hotkey`, `dictation.alwaysType`, `dictation.vaultPath`,
   `dictation.engine`, domain `com.symaira.desktop`), `DictationService.status`,
   the active vault (`VaultConfig`) for the vocabulary files.
4. **States:** off (only the switch row); enabled with Status row and the
   matching row below it: needs Microphone (Allow Microphone, Open System
   Settings), needs Accessibility (Allow Accessibility, Open System Settings),
   preparing (determinate progress for the speech model), ready (how to use),
   failed (critical status label "Speech model failed", below it a critical
   `SymairaNotice` "Speech Model Failed" with the cause and the next step, and
   **Try Again**; STATE-3). Options below the status: Key and Speech
   recognition (two-option `SymairaSegmentedControl`, FORM-5), Always type
   instead of paste, Vocabulary vault (optional override; the description names
   the vault actually used or says there is none). The download progress uses
   `SymairaProgressStyle` (STATE-7).
5. **Density:** form rows, 720 pt settings window.
6. **Platform:** macOS only. Both appearances: only `SymairaTheme` components
   and tokens.

Enable flow: switch on > confirmation dialog > **Enable Dictation** > macOS asks
for the microphone (first time only) > the speech model downloads with progress
> Accessibility is granted in System Settings (the pane opens from the row; the
status updates when the app becomes active again, and for two minutes after the
prompt the app also looks every 1.5 s, then stops until the app is activated
again) > Ready. Nothing is requested
at launch or install: at launch `resumeIfEnabled()` only re-arms dictation when
the system already grants everything, and downloads no model before that.

## Dictation indicator and result card (floating panels, D3b-2)

Two non-activating `NSPanel`s stay AppKit (they must never take focus from the
app being dictated into) with SwiftUI content from `SymairaTheme`: a capsule
indicator ("Listening", "Hands-free, tap the key to finish", "Transcribing", or
a short warning notice) and a card that holds the text when it could not be
inserted (secure input, no text field, window changed, Accessibility missing)
with **Copy** (primary; its width is reserved for the label "Copied", ACTION-2)
and **Close**. Colors come from `SymairaTokens` (`raised`, `line`, `critical`,
`warning`, `ink`). The panels never take focus, so VoiceOver gets an
announcement for each change (A11Y-2): "Listening", "Hands-free dictation. Tap
the key to finish.", "Transcribing", the notice text, the card text, and
"Dictation inserted" when the indicator went away after transcribing with
nothing else to say (not after Esc). Not verified in a running app on the build
machine (see the acceptance list in the package report).

## Old agent notice (new, D3b-2)

An inline `SymairaNotice` at the top of Settings > General and above the
recording panel on the Meetings screen, while an app with the bundle id of the
old Meet agent is installed (Launch Services lookup) or running:

- installed (dismissible, once dismissed it stays away): "Symaira Meet Is Still
  Installed" - recording and dictation are now part of Symaira Desktop; quit and
  remove it so two apps do not compete for the dictation key; permissions must
  be granted again to Symaira Desktop; nothing was changed or deleted.
- running (warning, not dismissible, returns after a dismissal): "Symaira Meet
  Is Running", same text with the running fact first.
- Buttons: **Open Privacy Settings** (menu: Microphone, Screen Recording,
  Accessibility) and **Show in Finder** (reveals the old app). Desktop never
  quits, launches or deletes the old app. The privacy button is a bare `Menu`
  in button style: CoreKit has no shared menu-button component yet (known gap,
  no product-local component).

## Dictation settings migration

At the first launch with dictation present, the four preference keys
`dictation.hotkey`, `dictation.alwaysType`, `dictation.vaultPath` and
`dictation.engine` are copied (never moved, never over a key already set in
Desktop) from the old agent's defaults domain into `com.symaira.desktop`,
guarded by `dictation.migration.v1`. **`dictation.enabled` is never copied**:
dictation listens to the keyboard and writes into other apps, so it starts in
this app only after a deliberate act here. If it was on in the old agent (and is
not already on here), `dictation.migration.wasEnabled` is set, which shows the
one-time hint in Settings (above). Until the user enables dictation in this app
nothing arms the key tap, shows the menu bar item, keeps the app running after
its last window, downloads a model or asks for a permission. The migration runs
from `main.swift` before `SymDeskApp.main()`, so it is finished before any
SwiftUI `@AppStorage` can read the keys (pinned by `DictationIsolationTests`);
`DictationHost` calls it again and the marker makes that a no-op. Vocabulary: `dictation.vaultPath` now means "override";
empty uses the vault open in Desktop (then `SYMDESK_VAULT`). Speech models keep
their caches (`~/Library/Application Support/FluidAudio/Models` for Parakeet,
`~/.cache/symmeet/models` for WhisperKit), so nothing is downloaded again.

## Behaviour changes

- **`symmeet transcribe`: a stop between transcribing and exporting (re-review M-4).**
  Before, a stop in that window made the next transition throw
  `JobError.invalidTransition` out of `run()`: a non-zero exit and the error JSON.
  Now the job ends `cancelled`, the command exits 0 and its JSON has
  `state: cancelled`. The window is in-process only: `symmeet job cancel` is refused
  while the job runs, and the MCP transcribe handler has no stop source, so its
  response does not change in practice. No in-repo consumer parses this output (a
  grep for `"transcribe"` in `Sources/SymDeskCore` and `Sources/SymDeskApp` finds
  none). Pinned by
  `TranscriptionPipelineTests.testSymmeetTranscribeStopBetweenTranscribingAndExportingReturnsCancelled`.
  There is no changelog entry: the desktop root has no `CHANGELOG.md`, `meet/` has
  none, and the changelogs in the repository belong to other products.
- **Launch badge (re-review R-1).** At launch the app reads the notification
  authorization before the first badge refresh, so a review count the previous
  session left on the badge is cleared at launch. A first-run grant refreshes the
  badge once. A denied status never prompts.

## Behaviour that is not visible in the cards

- Closing the last window: the app keeps running exactly while the menu bar item
  is present (recording active or paused, dictation enabled, or the setting on). Otherwise the previous behaviour applies. Today the app has no
  delegate and no terminate code, and CoreKit 0.23.0 `symairaWorkspaceWindow()`
  only sets the window and toolbar style, so the SwiftUI default for a
  `WindowGroup` app (keep running) applies. That default was established by
  reading, not by running the app.
- Quit while recording or paused: "Stop and Quit" / "Cancel". Quit while dictation
  is enabled needs no confirmation and no wait: dictation is momentary (audio only
  while the key is held, nothing is saved). `applicationWillTerminate` abandons a
  running dictation and puts the clipboard back synchronously, so quitting within
  0.4 s of a paste does not leave the dictated text on the clipboard (the paste
  that was just posted may then insert the old clipboard content: restoring wins
  over finishing the insertion).
- Quit while a recording is starting or being saved: the app waits (it does not
  terminate mid-save), then applies the rule above. Waiting and Stop and Quit
  are bounded by 30 s; after that the app quits and the unsaved audio stays in
  the staging folder (a log entry names it; the next launch shows the leftover
  notice).
- Storage: a recording is assembled in `<data>/.finalize-<id>` and published
  with one rename to `<data>/meetings/<id>`; folders are `0700`.
- Dock click with no visible window reopens the main window.
- Dock policy stays regular; no login item; no helper process.

## Dictation: what the isolation guard does and does not stop

Guarded in code and tests (`DictationIsolationTests`, `DictationHotkeyOriginTests`):
no MCP tool, CLI command (every crate is scanned), URL scheme, intent, XPC
service, AppleScript or notification reaches the engine; the engine and the
low-level capabilities (event tap, posted key events, pasteboard writes,
Accessibility prompt) exist only under `Sources/SymDeskApp/Dictation/`; the
switch, its keys and the migration are named outside that folder only at the
listed places with exact counts; and key events that another process posted
cannot start, extend or finish a dictation (a posted Esc may still cancel one).

Residual risks, accepted and not fixable inside the app:

- **`defaults write`.** `dictation.enabled` is a plain boolean in the
  `com.symaira.desktop` preferences. A process running as the user can write it
  (`defaults write com.symaira.desktop dictation.enabled -bool true`) and the
  app re-arms dictation at its next launch, but only if the microphone and
  Accessibility are already granted to Symaira Desktop; it never prompts at
  launch and never downloads a model before both are granted. A consent record
  that the app verifies (for example a marker written only through the enable
  dialog) would narrow this and is not built.
- **Forged hardware-looking events.** The origin check reads the sender's
  process id, which is 0 for events from the keyboard. A process that holds
  Accessibility could post an event with that field set to 0. Not granting
  Accessibility to agent profiles is the control that holds; the check is the
  speed bump in front of it. Remapping tools that act as a virtual HID device
  (Karabiner-Elements) arrive as hardware events and keep working.
- **Ambient sound.** Even a genuine start only records the microphone; an agent
  that can play audio and press the real key would be a different problem.
