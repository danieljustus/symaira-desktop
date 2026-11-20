# symaira-meet (Swift package of the Desktop app)

This directory is the Swift package that holds the meeting-capture, transcription and
dictation libraries of the [Symaira Desktop](../README.md) app. It was the standalone
`symaira-meet` repository until 2026-08-23 and is embedded in the `SymDesk` app target.

Recording, its consent step and the menu-bar controls, push-to-talk dictation and the
transcription of a stored recording all run inside the Symaira Desktop process (sources in
`Sources/SymDeskApp/Meet` and `Sources/SymDeskApp/Dictation`). Nothing outside the app's own
consent button can start a recording, and no MCP tool, CLI command or automation path starts
recording, dictation or processing.

## Libraries

| Product | Role |
| --- | --- |
| `SymMeetCore` | Versioned contracts, artifact storage, job lifecycle, `TranscriptionPipeline`, export renderers, paths |
| `SymMeetCapture` | Microphone and system-audio capture, capture permissions |
| `SymDictationCore` | Push-to-talk dictation: gesture machine, insertion policy, controller |
| `SymMeetWhisperKit`, `SymMeetParakeet`, `SymMeetSpeakerKit` | Speech and speaker engines behind `SymMeetCore` protocols |

The filesystem artifact is the durable source of truth; see [docs/architecture.md](docs/architecture.md)
and [docs/privacy.md](docs/privacy.md). Data stays where it always was:
`$XDG_DATA_HOME/symmeet` (default `~/.local/share/symmeet`), models in
`$XDG_CACHE_HOME/symmeet/models`. `symdesk meeting …` reads that store directly.

## Retired: the Symaira Meet agent, `symmeet` and `symmeet mcp` (removed 2026-11)

The separate **Symaira Meet** menu-bar app (`SymMeetAgent.app`, bundle id
`dev.symaira.symmeet.agent`), the `symmeet` command-line program and its MCP server
(`SymMeetMCP`) are gone from this repository. If you still have them installed:

- Quit **Symaira Meet** and remove `SymMeetAgent.app`. Symaira Desktop shows a notice while it
  is installed or running, because two apps would compete for the dictation key. Nothing is
  deleted for you.
- Grant Microphone, Screen Recording and Accessibility to **Symaira Desktop** again
  (permissions belong to the app's bundle identity).
- The dictation hotkey, "always type", vault path and engine of the old agent are copied once on
  first launch of the new app; the on/off switch is not, so dictation starts only after you
  enable it in Symaira Desktop. Your recordings, transcripts and downloaded models in the directories above are used as they are.
- The `symmeet` Homebrew formula and the `symmeet-agent` cask are already disabled upstream;
  `brew uninstall symmeet`, `brew uninstall --cask symmeet-agent` removes what is left. The cask's
  `zap` list covers `~/Library/Preferences/dev.symaira.symmeet.agent.plist` and
  `~/Library/Caches/dev.symaira.symmeet.agent`.
- Scripts that called `symmeet export`: `symdesk meeting import <id>` turns a stored meeting
  into a Markdown note in the document vault (`symdesk meeting available`, `list`, `show`,
  `refresh`, `segments`, `speakers` and `speaker` read the store and edit speaker labels). The other export formats and options of `symmeet export`
  (text, JSON, JSONL, SRT, VTT) have no command-line replacement.
- Clients of `symmeet mcp`: `symdesk mcp` offers read-only `meeting_list` and `meeting_get` for
  imported meeting notes. The recording, transcription and job-control tools of the old server
  have no replacement, by design: only the app's own controls start them.

## Build and test

```bash
swift build --package-path meet
swift test --package-path meet     # six hermetic test targets: no model download, no permission prompt
```

`swift test` needs a full Xcode (Command Line Tools lack XCTest); `make test` and
`make coverage` in this directory resolve one. Apache-2.0, see the repository [LICENSE](../LICENSE).
