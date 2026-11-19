// Throwaway generator/decoder for the D3c-rust golden files.
// Compiled together with the verbatim Swift sources:
//   meet/Sources/SymMeetCore/Speakers/SpeakerMap.swift
//   meet/Sources/SymMeetCore/Contracts/ContractError.swift  (ContractCodec)
//   meet/Sources/SymMeetCore/Contracts/EventEnvelope.swift  (MeetingLifecycleState)
// Usage: probe gen <outdir> | probe decode <speaker_map.json> <speaker_edits.jsonl>
import Foundation

let meeting = UUID(uuidString: "3C3C3C3C-0000-4000-8000-00000000D3C1")!
let eventID = UUID(uuidString: "E1E1E1E1-0000-4000-8000-0000000000E1")!
// 2023-11-14T22:13:20Z, with a fractional part to show it is dropped.
let when = Date(timeIntervalSince1970: 1_700_000_000.9)
let args = CommandLine.arguments

func line(_ event: SpeakerEditEvent) throws -> Data {
  // MeetingStore.appendSpeakerEdit: ContractCodec.encoder().encode(event) + 0x0A
  var data = try ContractCodec.encoder().encode(event)
  data.append(0x0A)
  return data
}

func event(
  _ kind: SpeakerEditKind, speaker: String? = nil, label: String? = nil,
  target: String? = nil, segment: UUID? = nil
) -> SpeakerEditEvent {
  SpeakerEditEvent(
    eventID: eventID, meetingID: meeting, kind: kind, speakerID: speaker, label: label,
    targetID: target, segmentID: segment, sequenceNumber: 1, occurredAt: when)
}

if args.count >= 3, args[1] == "gen" {
  let out = URL(fileURLWithPath: args[2], isDirectory: true)
  // MeetingStore.writeSpeakerMap: ContractCodec.encoder(prettyPrinted: true).encode(map)
  let map = try ContractCodec.encoder(prettyPrinted: true).encode(SpeakerMap(meetingID: meeting))
  try map.write(to: out.appending(path: "speaker_map.empty.json"))
  let items: [(String, SpeakerEditEvent)] = [
    ("event.label.jsonl", event(.label, speaker: "speaker_0", label: "Alice")),
    ("event.label_special.jsonl", event(.label, speaker: "speaker_2", label: "A/V \"team\" \\ \u{e9}")),
    ("event.merge.jsonl", event(.merge, speaker: "speaker_2", target: "speaker_1")),
    ("event.split.jsonl",
      event(.split, speaker: "speaker_0", segment: UUID(uuidString: "A3A3A3A3-0000-4000-8000-000000000003")!)),
    ("event.reset.jsonl", event(.reset)),
  ]
  for (name, item) in items { try line(item).write(to: out.appending(path: name)) }
  print("generated \(items.count + 1) files")
} else if args.count >= 4, args[1] == "decode" {
  let mapData = try Data(contentsOf: URL(fileURLWithPath: args[2]))
  let decoded = try ContractCodec.decoder().decode(SpeakerMap.self, from: mapData)
  print("map ok: meeting=\(decoded.meetingID) labels=\(decoded.labels.count) merged=\(decoded.mergedSpeakers.count) splits=\(decoded.splitSegments.count) last=\(decoded.lastEditSequence)")
  let text = try String(contentsOf: URL(fileURLWithPath: args[3]), encoding: .utf8)
  var count = 0
  for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
    let e = try ContractCodec.decoder().decode(SpeakerEditEvent.self, from: Data(raw.utf8))
    print("event ok: seq=\(e.sequenceNumber) kind=\(e.kind.rawValue) speaker=\(e.speakerID ?? "-") label=\(e.label ?? "-") target=\(e.targetID ?? "-") segment=\(e.segmentID?.uuidString ?? "-") at=\(e.occurredAt)")
    count += 1
  }
  print("events decoded: \(count)")
} else {
  print("usage: probe gen <dir> | decode <map> <events>")
  exit(2)
}
