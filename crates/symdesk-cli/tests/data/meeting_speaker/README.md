# Swift goldens for `symdesk meeting speaker`

Byte-exact output of the Swift Meet writer, used by `tests/meeting_speaker.rs`.
These are **not** frozen port fixtures; regenerate them if the Swift contract changes.

Generator: `golden_probe.swift` (this directory), compiled with the verbatim Swift sources

```
swiftc -o probe golden_probe.swift \
  meet/Sources/SymMeetCore/Speakers/SpeakerMap.swift \
  meet/Sources/SymMeetCore/Contracts/ContractError.swift \
  meet/Sources/SymMeetCore/Contracts/EventEnvelope.swift \
  meet/Sources/SymMeetCore/Contracts/JSONValue.swift
./probe gen <dir>
```

Swift lines mirrored by the probe:

- `speaker_map.empty.json`: `SpeakerMap(meetingID:)` through
  `ContractCodec.encoder(prettyPrinted: true).encode(map)`
  (`MeetingStore.writeSpeakerMap`, `Storage/MeetingStore.swift:391-403`), written by
  `AtomicFileWriter.write(data, ...)` with **no** trailing newline. `split_segments` is a
  `[UUID: String]` (`Speakers/SpeakerMap.swift:22`), which Codable encodes as an **array**
  (`[\n\n  ]` when empty), while `labels` / `merged_speakers` are `{\n\n  }`.
- `event.<kind>.jsonl`: `SpeakerEditEvent` (`SpeakerMap.swift:94-176`) through
  `ContractCodec.encoder().encode(event)` plus `0x0A` (`MeetingStore.appendSpeakerEdit`,
  `MeetingStore.swift:353-369`). Fixed `event_id` `E1E1E1E1-0000-4000-8000-0000000000E1`,
  `occurred_at` `2023-11-14T22:13:20Z` (from `1700000000.9`: fractions are dropped), sequence 1.
  The tests mask `event_id` and `occurred_at` on both sides, because the Rust writer
  generates them.
- `event.label_special.jsonl`: label `A/V "team" \ é` (`/` becomes `\/`, `é` stays raw UTF-8).

`./probe decode <speaker_map.json> <speaker_edits.jsonl>` decodes a Rust-written map and log with
`ContractCodec.decoder()` and the Swift types; the result is recorded in the package evidence
(`evidence/symaira/umbau-2026-11/d3c-rust/fix-swift-decode.log`).
