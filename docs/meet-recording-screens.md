# Meet recording screens

Screen cards (GUIDELINES.md section 2) for the in-app recording flow of package
D3b-1. CoreKit pin 0.23.0; only components that exist there are used.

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
   while paused. Present while a recording is active or paused, or while
   Settings > General > "Show recording controls in the menu bar" is on
   (`meet.menuBarEnabled`, default off).
2. **Job:** control a recording without the main window: the same panel as the
   Meetings screen, plus **Open Symaira Desktop**.
3. **Data:** the in-process `MeetingRecorder` only.
4. **States:** the panel states above; permission gate and failures appear in
   the item itself. No loading/empty states (nothing is fetched). The idle item
   shows the purpose entry.
5. **Density:** fixed 320 pt wide panel.
6. **Platform:** macOS only. Preference key `meet.menuBarEnabled`.

## Behaviour that is not visible in the cards

- Closing the last window: the app keeps running exactly while the menu bar item
  is present. Otherwise the previous behaviour applies. Today the app has no
  delegate and no terminate code, and CoreKit 0.23.0 `symairaWorkspaceWindow()`
  only sets the window and toolbar style, so the SwiftUI default for a
  `WindowGroup` app (keep running) applies. That default was established by
  reading, not by running the app.
- Quit while recording or paused: "Stop and Quit" / "Cancel".
- Quit while a recording is starting or being saved: the app waits (it does not
  terminate mid-save), then applies the rule above. Waiting and Stop and Quit
  are bounded by 30 s; after that the app quits and the unsaved audio stays in
  the staging folder (a log entry names it; the next launch shows the leftover
  notice).
- Storage: a recording is assembled in `<data>/.finalize-<id>` and published
  with one rename to `<data>/meetings/<id>`; folders are `0700`.
- Dock click with no visible window reopens the main window.
- Dock policy stays regular; no login item; no helper process.
