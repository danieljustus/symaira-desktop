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
   `symdesk`, seconds stale, refreshed after each saved recording); recorder
   state from the in-process `MeetingRecorder`; recordings are written to the
   Meet store (`$XDG_DATA_HOME/symmeet`, default `~/.local/share/symmeet`).
4. **States:**
   - Loading: "Loading meetings…" (`SymairaLoadingState`).
   - Empty: "No Meetings Yet" - "Press Record Meeting to capture one, or import
     a recording that the Meet store already holds." Shown only after a
     successful load with nothing listed, no unreadable file, no import error
     and no open panel. The next action is the primary button in the header.
   - Error: library load failure caption in the header; unreadable meeting
     files in "Needs Attention" with Reveal and Skip; import error below the
     list; recorder failure as a critical `SymairaNotice` with Dismiss.
   - Unreachable: when `symdesk meeting available` fails, the reason replaces
     the import list (not "No new meetings").
   - Recorder: permission gate, purpose, consent, starting, recording, paused,
     stopping, failed, saved (see the panel states below).
5. **Density:** library lane 320-420 pt wide, panel inside the lane above the
   list; list rows; review pane unchanged.
6. **Platform:** macOS only. Preference keys: none new on this screen
   (`meet.menuBarEnabled` is set in Settings).

### Recording panel states

| State | Content | Primary action |
|---|---|---|
| permission required | Microphone and Screen Recording rows, each with its own Allow button; Open Privacy Settings, Check Again, Cancel | none (permission buttons are secondary) |
| purpose entry | purpose field, caption saying it is required | Review Consent (disabled while empty, caption says why) |
| consent | consent text, Cancel | Confirm and Start Recording |
| starting / stopping | spinner with words | none |
| recording | red dot, "Recording", elapsed time, Pause | Stop and Save |
| paused | warning dot, "Paused", elapsed time, Resume | Stop and Save |
| failed | critical notice with the cause, Dismiss | none |
| saved | positive notice, Reveal in Finder, Dismiss | none |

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
- Dock click with no visible window reopens the main window.
- Dock policy stays regular; no login item; no helper process.
