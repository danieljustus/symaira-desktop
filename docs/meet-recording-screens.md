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
   **not** in the import list. Transcription does not run in the app yet (next
   package); until it does, the saved notice says so. The named hook for that
   processing is `MeetingRecorder.onRecordingStored`. A finished recording
   therefore does not trigger a list refresh.
4. **States:**
   - Loading: "Loading meetings…" (`SymairaLoadingState`) in the list area
     only, until both the imported list and the import list have arrived; it
     never covers the header, a notice or the recording panel.
   - Empty: "No Meetings Yet" - "Press Record Meeting to capture one.
     Recordings that have been transcribed are offered here for import." Shown
     only after both lists have loaded with nothing listed, no unreadable
     file, no import error and no open panel. The next action is the primary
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
| saved | positive notice: saved on this Mac, not transcribed yet, offered for import once it has been; Reveal in Finder, Dismiss | none |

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
   | failed | the error (critical) | Open Settings, Turn Off Dictation |

5. **Density:** inside the 320 pt panel, title row with status label, optional
   caption, one button row.
6. **Platform:** macOS only.

## Settings > General > Dictation (new, D3b-2)

1. **Destination:** `DeskSettingsView`, General page, a `SymairaFormSection`
   "Dictation" next to "Recording" (before "Vault"). At the top of the page,
   above everything, the old-agent notice when it applies (below).
2. **Job:** switch dictation on or off and set it up. The one primary action is
   **Allow Microphone** / **Allow Accessibility** while a permission is
   missing; the enable switch itself opens a confirmation sheet first
   (`SymairaSheetScaffold`, primary **Enable**).
3. **Data:** `DictationSettings` (UserDefaults keys `dictation.enabled`,
   `dictation.hotkey`, `dictation.alwaysType`, `dictation.vaultPath`,
   `dictation.engine`, domain `com.symaira.desktop`), `DictationService.status`,
   the active vault (`VaultConfig`) for the vocabulary files.
4. **States:** off (only the switch row); enabled with Status row and the
   matching row below it: needs Microphone (Allow Microphone, Open System
   Settings), needs Accessibility (Allow Accessibility, Open System Settings),
   preparing (determinate progress for the speech model), ready (how to use),
   failed (critical status label with the error text). Options below the status:
   Key, Speech recognition, Always type instead of paste, Vocabulary vault
   (optional override; the description names the vault actually used or says
   there is none).
5. **Density:** form rows, 720 pt settings window.
6. **Platform:** macOS only. Both appearances: only `SymairaTheme` components
   and tokens.

Enable flow: switch on > confirmation sheet > **Enable** > macOS asks for the
microphone (first time only) > the speech model downloads with progress >
Accessibility is granted in System Settings (the pane opens from the row; the
status updates when the app becomes active again) > Ready. Nothing is requested
at launch or install: at launch `resumeIfEnabled()` only re-arms dictation when
the system already grants everything, and downloads no model before that.

## Dictation indicator and result card (floating panels, D3b-2)

Two non-activating `NSPanel`s stay AppKit (they must never take focus from the
app being dictated into) with SwiftUI content from `SymairaTheme`: a capsule
indicator ("Listening", "Hands-free, tap the key to finish", "Transcribing", or
a short warning notice) and a card that holds the text when it could not be
inserted (secure input, no text field, window changed, Accessibility missing)
with **Copy** (primary) and **Close**. Colors come from `SymairaTokens`
(`raised`, `line`, `critical`, `warning`, `ink`). Not verified in a running app
on the build machine (see the acceptance list in the package report).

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
  quits, launches or deletes the old app.

## Dictation settings migration

At the first launch with dictation present, the five `dictation.*` keys are
copied (never moved, never over a key already set in Desktop) from the old
agent's defaults domain into `com.symaira.desktop`, guarded by
`dictation.migration.v1`. `dictation.enabled` is copied as stored; because the
permissions belong to the old identity, dictation then waits for the new grants
instead of starting. Vocabulary: `dictation.vaultPath` now means "override";
empty uses the vault open in Desktop (then `SYMDESK_VAULT`). Speech models keep
their caches (`~/Library/Application Support/FluidAudio/Models` for Parakeet,
`~/.cache/symmeet/models` for WhisperKit), so nothing is downloaded again.

## Behaviour that is not visible in the cards

- Closing the last window: the app keeps running exactly while the menu bar item
  is present (recording active or paused, dictation enabled, or the setting on). Otherwise the previous behaviour applies. Today the app has no
  delegate and no terminate code, and CoreKit 0.23.0 `symairaWorkspaceWindow()`
  only sets the window and toolbar style, so the SwiftUI default for a
  `WindowGroup` app (keep running) applies. That default was established by
  reading, not by running the app.
- Quit while recording or paused: "Stop and Quit" / "Cancel". Quit while dictation
  is enabled needs no confirmation and no wait: dictation is momentary (audio only
  while the key is held, nothing is saved).
- Quit while a recording is starting or being saved: the app waits (it does not
  terminate mid-save), then applies the rule above. Waiting and Stop and Quit
  are bounded by 30 s; after that the app quits and the unsaved audio stays in
  the staging folder (a log entry names it; the next launch shows the leftover
  notice).
- Storage: a recording is assembled in `<data>/.finalize-<id>` and published
  with one rename to `<data>/meetings/<id>`; folders are `0700`.
- Dock click with no visible window reopens the main window.
- Dock policy stays regular; no login item; no helper process.
