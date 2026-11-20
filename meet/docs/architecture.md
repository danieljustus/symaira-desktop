# Architecture

The filesystem artifact is the durable source of truth; indexes and projections can be
rebuilt from it.

```text
Symaira Desktop app (Sources/SymDeskApp/Meet, .../Dictation) -> SymMeetCapture, SymDictationCore,
                                                               SymMeetWhisperKit/Parakeet/SpeakerKit -> SymMeetCore
symdesk (Rust)  -> reads the Meet store directly (symdesk meeting …)
```

`SymMeetCore` owns versioned contracts, artifact storage, privacy enforcement, the job lifecycle
and processing-independent logic. The engines and capture libraries depend on it, never the
reverse. The Desktop app is the only host: it starts recording, dictation and transcription
after a deliberate action by the person using it. The former `symmeet` command-line program,
its MCP server and the separate menu-bar agent were removed (D4); the Rust core imports
recordings from the store without them.

Raw media and append-only events are the authoritative evidence. Corrected transcript text and
Markdown are user-editable projections. A projection must never overwrite engine output or
claim to be the raw record.

Audio tracks are separate (`microphone`, `system`, and `original`) so capture and later
processing can preserve provenance. Raw diarization uses anonymous `speaker_id` values; a
Markdown projection may link confirmed people without putting names into the diarization output.

Cross-language use (the Rust `symdesk` binary) is file-based and uses the documented snake_case
JSON contracts in `docs/contracts`; no Rust crate links Swift code.
