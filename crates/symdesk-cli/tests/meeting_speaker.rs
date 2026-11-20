//! `symdesk meeting speaker label|merge|split|reset` against the real binary, a
//! temp vault and a temp Meet store (issue #1404, package D3c).
//!
//! The edit contract is the Swift one: `SpeakerEditor` / `SpeakerEditEvent` /
//! `SpeakerMap` (`meet/Sources/SymMeetCore/Speakers/`), the former
//! `symmeet speaker` command (removed in D4;
//! `meet/Sources/symmeet/Commands/SpeakerCommand.swift` at commit 5cae0fa9e)
//! and `MeetingStore.appendSpeakerEdit` / `writeSpeakerMap`. The recording
//! fixture is built here in the exact on-disk shape the Swift `Codable` types
//! produce (snake_case keys, upper-case UUIDs, ISO-8601 without fractions).
//!
//! The Swift caller (`DeskCore.meetingSpeaker*`) decodes every `--json` answer as
//! `[String: String]` and then runs `meeting refresh --apply` and re-reads
//! `meeting segments` / `meeting speakers`; the tests below pin both halves.
#[path = "../../test-support/process_env.rs"]
mod process_env;
use process_env::IsolatedEnvironment;

use serde_json::Value;
use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    process::Command,
    sync::atomic::{AtomicUsize, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

const ID: &str = "3c3c3c3c-0000-4000-8000-00000000d3c1";
const KITCHEN: &str = "11111111-1111-1111-1111-111111111111";
const FIXTURES: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures");
/// Swift-generated goldens (`tests/data/meeting_speaker/README.md`).
const GOLDEN: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/data/meeting_speaker");
const START: &str = "<!-- symmeet-transcript:start -->";
const END: &str = "<!-- symmeet-transcript:end -->";

// Segment ids as Swift writes them (`UUID.uuidString`: upper case).
const S1: &str = "A1A1A1A1-0000-4000-8000-000000000001"; // speaker_0
const S2: &str = "A2A2A2A2-0000-4000-8000-000000000002"; // speaker_1
const S3: &str = "A3A3A3A3-0000-4000-8000-000000000003"; // speaker_0
const S4: &str = "A4A4A4A4-0000-4000-8000-000000000004"; // speaker_2, edited text

struct Run {
    code: i32,
    stdout: String,
    stderr: String,
}

impl Run {
    fn json(&self) -> Value {
        serde_json::from_str(&self.stdout)
            .unwrap_or_else(|error| panic!("stdout is not JSON ({error}): {:?}", self.stdout))
    }
}

struct Sandbox {
    root: PathBuf,
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn copy_tree(from: &Path, to: &Path) {
    fs::create_dir_all(to).unwrap();
    for entry in fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let target = to.join(entry.file_name());
        if entry.file_type().unwrap().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            fs::copy(entry.path(), target).unwrap();
        }
    }
}

/// Every file below `dir` (relative path -> bytes).
fn snapshot_tree(dir: &Path) -> BTreeMap<String, Vec<u8>> {
    fn walk(base: &Path, dir: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries {
            let entry = entry.unwrap();
            let path = entry.path();
            let key = path.strip_prefix(base).unwrap().display().to_string();
            let kind = entry.file_type().unwrap();
            if kind.is_symlink() {
                out.insert(
                    key,
                    fs::read_link(&path)
                        .unwrap()
                        .display()
                        .to_string()
                        .into_bytes(),
                );
            } else if kind.is_dir() {
                out.insert(format!("{key}/"), Vec::new());
                walk(base, &path, out);
            } else {
                out.insert(key, fs::read(&path).unwrap());
            }
        }
    }
    let mut out = BTreeMap::new();
    walk(dir, dir, &mut out);
    out
}

impl Sandbox {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let root = std::env::temp_dir().join(format!(
            "symdesk-meeting-speaker-{}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(root.join("vault")).unwrap();
        fs::create_dir_all(root.join("home")).unwrap();
        fs::create_dir_all(root.join("bin")).unwrap();
        Self { root }
    }

    fn vault(&self) -> PathBuf {
        self.root.join("vault")
    }

    /// `$XDG_DATA_HOME/symmeet` of `run`.
    fn store(&self) -> PathBuf {
        self.root.join("xdg-data/symmeet")
    }

    fn recording(&self, id: &str) -> PathBuf {
        self.store().join("meetings").join(id)
    }

    fn note(&self, id: &str) -> PathBuf {
        self.vault().join(format!("meetings/meeting-{id}.md"))
    }

    fn rel(&self, id: &str) -> String {
        format!("meetings/meeting-{id}.md")
    }

    fn command(&self) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_symdesk"));
        command
            .current_dir(&self.root)
            .isolated_env()
            .env("HOME", self.root.join("home"))
            .env("USERPROFILE", self.root.join("home"))
            .env("XDG_CONFIG_HOME", self.root.join("config"))
            .env("XDG_DATA_HOME", self.root.join("xdg-data"))
            .env("XDG_CACHE_HOME", self.root.join("cache"))
            .env("TZ", "UTC")
            .env("LANG", "C")
            .env("LC_ALL", "C")
            .env("PATH", self.root.join("bin"));
        command
    }

    /// `symdesk <args> --vault <vault>`.
    fn run(&self, args: &[&str]) -> Run {
        let vault = self.vault();
        let mut all: Vec<&str> = args.to_vec();
        all.push("--vault");
        all.push(vault.to_str().unwrap());
        let output = self.command().args(&all).output().expect("run symdesk");
        Run {
            code: output.status.code().unwrap_or(-1),
            stdout: String::from_utf8(output.stdout).expect("utf-8 stdout"),
            stderr: String::from_utf8(output.stderr).expect("utf-8 stderr"),
        }
    }

    /// A finished recording with three diarization speakers, laid out like
    /// `MeetingStore.create` + the pipeline: `manifest.json`,
    /// `segments.raw.jsonl`, `turns.raw.jsonl`, plus the audio the manifest names.
    fn record(&self) {
        let dir = self.recording(ID);
        fs::create_dir_all(&dir).unwrap();
        let manifest = format!(
            r#"{{
  "schema_version": 1,
  "meeting_id": "{upper}",
  "source": "live_capture",
  "created_at": "2025-03-04T09:00:00Z",
  "updated_at": "2025-03-04T09:30:00Z",
  "audio_tracks": [
    {{
      "track_id": "B0B0B0B0-0000-4000-8000-0000000000B0",
      "kind": "microphone",
      "relative_path": "audio.m4a"
    }}
  ],
  "language": "en",
  "job": {{
    "job_id": "C0C0C0C0-0000-4000-8000-0000000000C0",
    "state": "completed",
    "engine": {{
      "engine_id": "whisperkit",
      "model_id": "tiny",
      "model_version": "openai_whisper-tiny"
    }}
  }},
  "consent": {{
    "status": "required"
  }},
  "retention": {{
    "policy": "keep"
  }}
}}
"#,
            upper = ID.to_ascii_uppercase()
        );
        fs::write(dir.join("manifest.json"), manifest).unwrap();
        fs::write(dir.join("audio.m4a"), b"not really audio\x00\x01\x02").unwrap();
        let track = "B0B0B0B0-0000-4000-8000-0000000000B0";
        let segment = |id: &str, speaker: &str, start: i64, end: i64, text: &str, edited: &str| {
            let mut value = serde_json::json!({
                "schema_version": 1, "segment_id": id, "track_id": track,
                "speaker_id": speaker, "start_ms": start, "end_ms": end,
                "engine_text": text, "revision": "engine",
            });
            if !edited.is_empty() {
                value["edited_text"] = edited.into();
                value["revision"] = "user_corrected".into();
            }
            value.to_string()
        };
        let segments = [
            segment(S1, "speaker_0", 0, 2000, "Good morning.", ""),
            segment(S2, "speaker_1", 2000, 4000, "Hello there.", ""),
            segment(S3, "speaker_0", 4000, 6000, "Agenda first.", ""),
            segment(S4, "speaker_2", 6000, 8000, "Sounds good", "Sounds good!"),
        ];
        fs::write(dir.join("segments.raw.jsonl"), segments.join("\n") + "\n").unwrap();
        let turn = |n: u32, speaker: &str, start: i64, end: i64| {
            serde_json::json!({
                "schema_version": 1,
                "turn_id": format!("D0D0D0D0-0000-4000-8000-00000000000{n}"),
                "speaker_id": speaker, "start_ms": start, "end_ms": end,
                "confidence": 0.9, "is_overlapping": false, "provenance": "engine",
            })
            .to_string()
        };
        let turns = [
            turn(1, "speaker_0", 0, 2000),
            turn(2, "speaker_1", 2000, 4000),
            turn(3, "speaker_0", 4000, 6000),
            turn(4, "speaker_2", 6000, 8000),
        ];
        fs::write(dir.join("turns.raw.jsonl"), turns.join("\n") + "\n").unwrap();
    }

    /// `record` + `meeting import`; returns the note path argument.
    fn imported(&self) -> String {
        self.record();
        let run = self.run(&["meeting", "import", ID]);
        assert_eq!(run.code, 0, "{}", run.stderr);
        self.rel(ID)
    }

    fn speakers(&self) -> Vec<(String, String)> {
        let run = self.run(&["meeting", "speakers", &self.rel(ID), "--json"]);
        assert_eq!(run.code, 0, "{}", run.stderr);
        run.json()
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| {
                (
                    entry["speaker_id"].as_str().unwrap().to_owned(),
                    entry["label"].as_str().unwrap().to_owned(),
                )
            })
            .collect()
    }

    /// `(segment_id, speaker_id)` in chronological order.
    fn segment_speakers(&self) -> Vec<(String, String)> {
        let run = self.run(&["meeting", "segments", &self.rel(ID), "--json"]);
        assert_eq!(run.code, 0, "{}", run.stderr);
        run.json()
            .as_array()
            .unwrap()
            .iter()
            .map(|entry| {
                (
                    entry["segment_id"].as_str().unwrap().to_owned(),
                    entry["speaker_id"].as_str().unwrap().to_owned(),
                )
            })
            .collect()
    }

    fn edit_lines(&self) -> Vec<String> {
        fs::read_to_string(self.recording(ID).join("speaker_edits.jsonl"))
            .unwrap_or_default()
            .lines()
            .map(str::to_owned)
            .collect()
    }
}

fn pair(a: &str, b: &str) -> (String, String) {
    (a.to_owned(), b.to_owned())
}

fn between_markers(note: &str) -> &str {
    let start = note.find(START).expect("start marker") + START.len();
    let end = note.find(END).expect("end marker");
    &note[start..end]
}

/// Replaces the two generated values of an event line (`event_id`, `occurred_at`).
fn mask(line: &str) -> String {
    let mut out = line.to_owned();
    for key in ["event_id", "occurred_at"] {
        let needle = format!("\"{key}\":\"");
        let at = out
            .find(&needle)
            .unwrap_or_else(|| panic!("{key} in {line}"))
            + needle.len();
        let end = at + out[at..].find('"').unwrap();
        out.replace_range(at..end, "*");
    }
    out
}

/// The bytes of a Swift-generated golden file.
fn golden(name: &str) -> Vec<u8> {
    fs::read(Path::new(GOLDEN).join(name)).unwrap_or_else(|error| panic!("golden {name}: {error}"))
}

/// A golden event line with the two generated values masked like `mask`.
fn golden_event(name: &str) -> String {
    let text = String::from_utf8(golden(name)).unwrap();
    let line = text.strip_suffix('\n').expect("a golden line ends in LF");
    format!("{}\n", mask(line))
}

/// The raw log bytes of the only event, with the generated values masked.
fn masked_log(sandbox: &Sandbox) -> String {
    let log = fs::read_to_string(sandbox.recording(ID).join("speaker_edits.jsonl")).unwrap();
    let line = log.strip_suffix('\n').expect("the log ends in LF");
    assert!(!line.contains('\n'), "exactly one event: {log:?}");
    format!("{}\n", mask(line))
}

fn assert_flat_strings(value: &Value) {
    let object = value.as_object().expect("a JSON object");
    assert!(!object.is_empty());
    for (key, entry) in object {
        assert!(entry.is_string(), "{key} is not a string in {value}");
    }
}

// ------------------------------------------------------------------- label

#[test]
fn label_writes_one_swift_edit_event_and_speakers_shows_the_label() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "label",
        &note,
        "speaker_0",
        "Alice",
        "--json",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(run.stderr, "");
    assert_flat_strings(&run.json());
    assert_eq!(run.json()["status"], "labeled");

    let lines = sandbox.edit_lines();
    assert_eq!(lines.len(), 1);
    // `ContractCodec.encoder()`: sorted keys, compact; UUIDs upper case. The
    // Swift-generated golden, byte for byte.
    assert_eq!(masked_log(&sandbox), golden_event("event.label.jsonl"));
    let event: Value = serde_json::from_str(&lines[0]).unwrap();
    let event_id = event["event_id"].as_str().unwrap();
    assert_eq!(event_id, event_id.to_ascii_uppercase());
    assert_eq!(event_id.len(), 36);
    assert_eq!(&event_id[14..15], "4", "a version 4 UUID: {event_id}");
    let stamp = event["occurred_at"].as_str().unwrap();
    assert!(
        stamp.len() == 20 && stamp.ends_with('Z') && !stamp.contains('.'),
        "ISO-8601 without fractional seconds: {stamp}"
    );

    assert_eq!(
        sandbox.speakers(),
        [
            pair("speaker_0", "Alice"),
            pair("speaker_1", "speaker_1"),
            pair("speaker_2", "speaker_2"),
        ]
    );
}

#[test]
fn label_text_mode_prints_one_short_line() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&["meeting", "speaker", "label", &note, "speaker_1", "Bob"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(run.stdout, "Labeled speaker_1 as 'Bob'.\n");
    assert_eq!(run.stderr, "");
}

#[test]
fn a_literal_id_placeholder_in_a_label_is_printed_as_typed() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "label",
        &note,
        "speaker_1",
        "{id} team",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(run.stdout, "Labeled speaker_1 as '{id} team'.\n");
}

#[test]
fn labels_append_with_increasing_sequence_numbers_and_the_last_label_wins() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    for (speaker, label) in [
        ("speaker_0", "Alice"),
        ("speaker_1", "Bob"),
        ("speaker_0", "Al"),
    ] {
        let run = sandbox.run(&["meeting", "speaker", "label", &note, speaker, label]);
        assert_eq!(run.code, 0, "{}", run.stderr);
    }
    let lines = sandbox.edit_lines();
    assert_eq!(lines.len(), 3);
    for (index, line) in lines.iter().enumerate() {
        let event: Value = serde_json::from_str(line).unwrap();
        assert_eq!(event["sequence_number"], index as i64 + 1);
    }
    assert_eq!(
        sandbox.speakers(),
        [
            pair("speaker_0", "Al"),
            pair("speaker_1", "Bob"),
            pair("speaker_2", "speaker_2"),
        ]
    );
}

#[test]
fn an_existing_log_keeps_its_bytes_and_the_sequence_continues() {
    let sandbox = Sandbox::new();
    copy_tree(
        &Path::new(FIXTURES)
            .join("meet-store/meetings")
            .join(KITCHEN),
        &sandbox.recording(KITCHEN),
    );
    assert_eq!(sandbox.run(&["meeting", "import", KITCHEN]).code, 0);
    let log = sandbox.recording(KITCHEN).join("speaker_edits.jsonl");
    let before = fs::read(&log).unwrap();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "label",
        &sandbox.rel(KITCHEN),
        "speaker_unknown",
        "Guest",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    let after = fs::read(&log).unwrap();
    assert!(
        after.starts_with(&before),
        "earlier events are kept byte for byte"
    );
    let added = String::from_utf8(after[before.len()..].to_vec()).unwrap();
    let event: Value = serde_json::from_str(added.trim_end()).unwrap();
    assert_eq!(event["sequence_number"], 3);
    assert!(added.ends_with('\n'));
}

#[test]
fn a_label_with_a_slash_is_escaped_like_foundations_encoder() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "label",
        &note,
        "speaker_2",
        "A/V team",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    let lines = sandbox.edit_lines();
    assert!(
        lines[0].contains("\"label\":\"A\\/V team\""),
        "{}",
        lines[0]
    );
    assert_eq!(sandbox.speakers()[2], pair("speaker_2", "A/V team"));
}

#[test]
fn a_label_does_not_change_the_swift_transcript_of_the_note() {
    // The transcript block is `symmeet export` output (speaker ids), which does
    // not apply labels; refresh therefore has nothing to change for a label.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    assert_eq!(
        sandbox
            .run(&["meeting", "speaker", "label", &note, "speaker_0", "Alice"])
            .code,
        0
    );
    let refresh = sandbox.run(&["meeting", "refresh", &note, "--json"]);
    assert_eq!(refresh.code, 0, "{}", refresh.stderr);
    assert_eq!(refresh.json()["changed"], false);
}

// ------------------------------------------------------------------- merge

#[test]
fn merge_moves_the_segments_of_the_source_to_the_target_and_drops_the_source() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "merge",
        &note,
        "speaker_1",
        "speaker_0",
        "--json",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_flat_strings(&run.json());
    assert_eq!(run.json()["status"], "merged");

    let lines = sandbox.edit_lines();
    assert_eq!(
        mask(&lines[0]),
        format!(
            "{{\"event_id\":\"*\",\"kind\":\"merge\",\"meeting_id\":\"{}\",\"occurred_at\":\"*\",\"schema_version\":1,\"sequence_number\":1,\"speaker_id\":\"speaker_1\",\"target_id\":\"speaker_0\"}}",
            ID.to_ascii_uppercase()
        )
    );
    assert_eq!(
        sandbox.segment_speakers(),
        [
            pair(S1, "speaker_0"),
            pair(S2, "speaker_0"),
            pair(S3, "speaker_0"),
            pair(S4, "speaker_2"),
        ]
    );
    assert_eq!(
        sandbox.speakers(),
        [
            pair("speaker_0", "speaker_0"),
            pair("speaker_2", "speaker_2")
        ]
    );
}

#[test]
fn merge_text_mode_and_the_refresh_preview_show_the_new_speaker() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "merge",
        &note,
        "speaker_1",
        "speaker_0",
    ]);
    assert_eq!(run.stdout, "Merged speaker_1 into speaker_0.\n");

    let preview = sandbox.run(&["meeting", "refresh", &note, "--json"]);
    assert_eq!(preview.code, 0, "{}", preview.stderr);
    let preview = preview.json();
    assert_eq!(preview["changed"], true);
    assert_eq!(preview["applied"], false);
    let diff: Vec<&str> = preview["diff_lines"]
        .as_array()
        .unwrap()
        .iter()
        .map(|line| line.as_str().unwrap())
        .collect();
    assert!(
        diff.contains(&"- **speaker_1** [00:00:02.000 - 00:00:04.000]"),
        "{diff:?}"
    );
    assert!(
        diff.contains(&"+ **speaker_0** [00:00:02.000 - 00:00:04.000]"),
        "{diff:?}"
    );

    // The app's next step: refresh --apply rewrites only the transcript block.
    let applied = sandbox.run(&["meeting", "refresh", &note, "--apply", "--json"]);
    assert_eq!(applied.code, 0, "{}", applied.stderr);
    assert_eq!(applied.json()["applied"], true);
    let text = fs::read_to_string(sandbox.note(ID)).unwrap();
    let transcript = between_markers(&text);
    assert!(transcript.contains("**speaker_0** [00:00:02.000 - 00:00:04.000]\n\nHello there."));
    assert!(!transcript.contains("**speaker_1**"));
    assert!(!transcript.contains("- speaker_1"), "participants list too");
}

#[test]
fn merge_moves_the_label_of_the_source_with_it() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    for args in [
        ["label", note.as_str(), "speaker_1", "Bob"],
        ["merge", note.as_str(), "speaker_1", "speaker_0"],
    ] {
        let mut full = vec!["meeting", "speaker"];
        full.extend(args);
        assert_eq!(sandbox.run(&full).code, 0);
    }
    assert_eq!(sandbox.speakers()[0], pair("speaker_0", "Bob"));
}

#[test]
fn a_merged_speaker_cannot_be_edited_again_and_nothing_is_written() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    assert_eq!(
        sandbox
            .run(&[
                "meeting",
                "speaker",
                "merge",
                &note,
                "speaker_1",
                "speaker_0"
            ])
            .code,
        0
    );
    let before = snapshot_tree(&sandbox.store());
    for args in [
        vec!["label", note.as_str(), "speaker_1", "Bob"],
        vec!["merge", note.as_str(), "speaker_1", "speaker_2"],
        vec!["merge", note.as_str(), "speaker_2", "speaker_1"],
    ] {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        let run = sandbox.run(&full);
        assert_eq!(run.code, 1, "{args:?}");
        assert!(run.stderr.contains("merged"), "{args:?}: {}", run.stderr);
    }
    assert_eq!(snapshot_tree(&sandbox.store()), before);
}

// ------------------------------------------------------------------- split

#[test]
fn split_gives_the_named_segment_a_new_speaker_id() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_0",
        "--segment",
        S3,
        "--json",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_flat_strings(&run.json());
    assert_eq!(run.json()["status"], "split");
    // `SpeakerEditor.replay`: "speaker_split_" + first eight characters of the
    // upper-case segment UUID.
    assert_eq!(run.json()["new_speaker_id"], "speaker_split_A3A3A3A3");

    let lines = sandbox.edit_lines();
    assert_eq!(
        mask(&lines[0]),
        format!(
            "{{\"event_id\":\"*\",\"kind\":\"split\",\"meeting_id\":\"{}\",\"occurred_at\":\"*\",\"schema_version\":1,\"segment_id\":\"{S3}\",\"sequence_number\":1,\"speaker_id\":\"speaker_0\"}}",
            ID.to_ascii_uppercase()
        )
    );
    assert_eq!(
        sandbox.segment_speakers(),
        [
            pair(S1, "speaker_0"),
            pair(S2, "speaker_1"),
            pair(S3, "speaker_split_A3A3A3A3"),
            pair(S4, "speaker_2"),
        ]
    );
    assert_eq!(
        sandbox.speakers(),
        [
            pair("speaker_0", "speaker_0"),
            pair("speaker_1", "speaker_1"),
            pair("speaker_2", "speaker_2"),
            pair("speaker_split_A3A3A3A3", "speaker_split_A3A3A3A3"),
        ]
    );
}

#[test]
fn split_accepts_a_lower_case_segment_id_and_writes_it_upper_case() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let lower = S1.to_ascii_lowercase();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_0",
        "--segment",
        &lower,
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(run.stdout, format!("Split segment {S1} from speaker_0.\n"));
    assert!(sandbox.edit_lines()[0].contains(&format!("\"segment_id\":\"{S1}\"")));
}

#[test]
fn split_of_a_segment_that_belongs_to_another_speaker_is_refused() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let before = snapshot_tree(&sandbox.store());
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_1",
        "--segment",
        S3,
    ]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains("speaker_0"), "{}", run.stderr);
    assert_eq!(snapshot_tree(&sandbox.store()), before);
}

#[test]
fn after_a_merge_the_split_names_the_merged_into_speaker() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    assert_eq!(
        sandbox
            .run(&[
                "meeting",
                "speaker",
                "merge",
                &note,
                "speaker_1",
                "speaker_0"
            ])
            .code,
        0
    );
    // S2 is now `speaker_0` for the app (it reads `meeting segments`).
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_0",
        "--segment",
        S2,
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(
        sandbox.segment_speakers()[1],
        pair(S2, "speaker_split_A2A2A2A2")
    );
}

// ------------------------------------------------------------------- reset

#[test]
fn every_event_kind_equals_the_swift_golden_byte_for_byte() {
    let cases: [(&str, Vec<&str>); 5] = [
        ("event.label.jsonl", vec!["label", "speaker_0", "Alice"]),
        (
            "event.label_special.jsonl",
            vec!["label", "speaker_2", "A/V \"team\" \\ \u{e9}"],
        ),
        ("event.merge.jsonl", vec!["merge", "speaker_2", "speaker_1"]),
        (
            "event.split.jsonl",
            vec!["split", "speaker_0", "--segment", S3],
        ),
        ("event.reset.jsonl", vec!["reset"]),
    ];
    for (name, args) in cases {
        let sandbox = Sandbox::new();
        let note = sandbox.imported();
        let mut full = vec!["meeting", "speaker", args[0], note.as_str()];
        full.extend(&args[1..]);
        let run = sandbox.run(&full);
        assert_eq!(run.code, 0, "{name}: {}", run.stderr);
        assert_eq!(masked_log(&sandbox), golden_event(name), "{name}");
    }
}

#[test]
fn reset_restores_the_original_diarization_and_keeps_the_history() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let original_speakers = sandbox.speakers();
    let original_segments = sandbox.segment_speakers();
    for args in [
        vec!["label", note.as_str(), "speaker_2", "Carol"],
        vec!["merge", note.as_str(), "speaker_1", "speaker_0"],
        vec!["split", note.as_str(), "speaker_0", "--segment", S3],
    ] {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        assert_eq!(sandbox.run(&full).code, 0, "{args:?}");
    }
    assert_ne!(sandbox.speakers(), original_speakers);

    let run = sandbox.run(&["meeting", "speaker", "reset", &note, "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_flat_strings(&run.json());
    assert_eq!(run.json()["status"], "reset");

    assert_eq!(sandbox.speakers(), original_speakers);
    assert_eq!(sandbox.segment_speakers(), original_segments);
    let lines = sandbox.edit_lines();
    assert_eq!(
        lines.len(),
        4,
        "reset is an event; the log is never truncated"
    );
    // `reset` is the fourth event of this log; the golden has sequence 1.
    assert_eq!(
        mask(&lines[3]),
        mask(
            &golden_event("event.reset.jsonl")
                .replace("\"sequence_number\":1", "\"sequence_number\":4")
        )
        .trim_end()
    );

    // `SpeakerCommand.SpeakerReset` also writes the empty derived `SpeakerMap`:
    // byte for byte what Swift's `ContractCodec.encoder(prettyPrinted: true)`
    // writes (`split_segments` is an array, no trailing newline).
    assert_eq!(
        fs::read(sandbox.recording(ID).join("speaker_map.json")).unwrap(),
        golden("speaker_map.empty.json")
    );
    // The transcript is back to the recording's.
    let refresh = sandbox.run(&["meeting", "refresh", &note, "--json"]);
    assert_eq!(refresh.json()["changed"], false);
}

#[test]
fn reset_text_mode_and_edits_after_a_reset_start_from_the_raw_diarization() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    assert_eq!(
        sandbox
            .run(&[
                "meeting",
                "speaker",
                "merge",
                &note,
                "speaker_1",
                "speaker_0"
            ])
            .code,
        0
    );
    let run = sandbox.run(&["meeting", "speaker", "reset", &note]);
    assert_eq!(run.stdout, format!("Reset all speaker edits for {ID}.\n"));
    // speaker_1 exists again, so it can be merged the other way round.
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "merge",
        &note,
        "speaker_0",
        "speaker_1",
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(sandbox.edit_lines().len(), 3);
    assert_eq!(
        sandbox.speakers(),
        [
            pair("speaker_1", "speaker_1"),
            pair("speaker_2", "speaker_2")
        ]
    );
}

// ------------------------------------------------- errors, no partial writes

#[test]
fn invalid_requests_fail_with_one_clear_error_and_write_nothing() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let long_label = "x".repeat(129);
    let cases: Vec<(Vec<&str>, &str)> = vec![
        (vec!["label", &note, "speaker_9", "Zed"], "speaker_9"),
        (vec!["label", &note, "speaker_0", ""], "label"),
        (vec!["label", &note, "speaker_0", "   "], "label"),
        (vec!["label", &note, "speaker_0", &long_label], "label"),
        (vec!["label", &note, "speaker_0", "two\nlines"], "label"),
        (vec!["merge", &note, "speaker_0", "speaker_0"], "itself"),
        (vec!["merge", &note, "speaker_9", "speaker_0"], "speaker_9"),
        (vec!["merge", &note, "speaker_0", "speaker_9"], "speaker_9"),
        (
            vec!["split", &note, "speaker_0", "--segment", "not-a-uuid"],
            "not-a-uuid",
        ),
        (
            vec![
                "split",
                &note,
                "speaker_0",
                "--segment",
                "FFFFFFFF-0000-4000-8000-00000000FFFF",
            ],
            "FFFFFFFF",
        ),
        (
            vec!["split", &note, "speaker_9", "--segment", S1],
            "speaker_9",
        ),
        (vec!["split", &note, "speaker_0"], "segment"),
    ];
    let before = snapshot_tree(&sandbox.store());
    let note_before = fs::read(sandbox.note(ID)).unwrap();
    for (args, needle) in cases {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        let run = sandbox.run(&full);
        assert_eq!(run.code, 1, "{args:?}");
        assert_eq!(run.stdout, "", "{args:?}");
        assert_eq!(run.stderr.lines().count(), 1, "{args:?}: {}", run.stderr);
        assert!(run.stderr.contains(needle), "{args:?}: {}", run.stderr);
        // --json: the vault-wide convention, `{"error": ...}` on stdout.
        let mut json = full.clone();
        json.push("--json");
        let run = sandbox.run(&json);
        assert_eq!(run.code, 1, "{json:?}");
        assert!(
            run.json()["error"].as_str().unwrap().contains(needle),
            "{json:?}"
        );
        assert_eq!(
            snapshot_tree(&sandbox.store()),
            before,
            "{args:?}: no partial write"
        );
    }
    assert_eq!(fs::read(sandbox.note(ID)).unwrap(), note_before);
}

#[test]
fn a_speaker_that_only_the_segments_name_cannot_be_edited_like_in_swift() {
    // `SpeakerAligner` gives a segment that no turn covers `speaker_unknown`.
    // `symmeet speaker` and the pipeline replay validate against the speakers
    // of `turns.raw.jsonl` only, so a log naming this speaker would poison the
    // Swift projection. The panel still lists it (read-only).
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let dir = sandbox.recording(ID);
    let mut segments = fs::read_to_string(dir.join("segments.raw.jsonl")).unwrap();
    segments.push_str(&format!(
        "{}\n",
        serde_json::json!({
            "schema_version": 1,
            "segment_id": "A5A5A5A5-0000-4000-8000-000000000005",
            "track_id": "B0B0B0B0-0000-4000-8000-0000000000B0",
            "speaker_id": "speaker_unknown", "start_ms": 8000, "end_ms": 9000,
            "engine_text": "Anyone there?", "revision": "engine",
        })
    ));
    fs::write(dir.join("segments.raw.jsonl"), segments).unwrap();
    assert!(
        sandbox
            .speakers()
            .contains(&pair("speaker_unknown", "speaker_unknown")),
        "listed"
    );

    let cases: Vec<Vec<&str>> = vec![
        vec!["label", &note, "speaker_unknown", "Guest"],
        vec!["merge", &note, "speaker_unknown", "speaker_0"],
        vec!["merge", &note, "speaker_0", "speaker_unknown"],
        vec![
            "split",
            &note,
            "speaker_unknown",
            "--segment",
            "A5A5A5A5-0000-4000-8000-000000000005",
        ],
    ];
    let before = snapshot_tree(&sandbox.store());
    for args in cases {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        let run = sandbox.run(&full);
        assert_eq!(run.code, 1, "{args:?}");
        assert_eq!(run.stderr.lines().count(), 1, "{args:?}: {}", run.stderr);
        assert!(
            run.stderr.contains("speaker_unknown") && run.stderr.contains("turns.raw.jsonl"),
            "{args:?}: {}",
            run.stderr
        );
        assert_eq!(
            snapshot_tree(&sandbox.store()),
            before,
            "{args:?}: nothing written"
        );
    }
}

/// A Swift-written log with one label event.
fn write_label_log(sandbox: &Sandbox, label: &str) {
    let event = serde_json::json!({
        "schema_version": 1,
        "event_id": "E1E1E1E1-0000-4000-8000-0000000000E1",
        "meeting_id": ID.to_ascii_uppercase(),
        "kind": "label", "speaker_id": "speaker_0", "label": label,
        "sequence_number": 1, "occurred_at": "2025-03-04T09:10:00Z",
    });
    fs::write(
        sandbox.recording(ID).join("speaker_edits.jsonl"),
        format!("{event}\n"),
    )
    .unwrap();
}

#[test]
fn the_reader_counts_grapheme_clusters_like_swift_and_accepts_what_swift_accepted() {
    // `SpeakerEditor.replay` checks `label.count <= 128`: `String.count` is the
    // number of grapheme clusters, so 128 x "e" + U+0301 (256 scalars) is valid.
    let sandbox = Sandbox::new();
    sandbox.imported();
    let label = "e\u{301}".repeat(128);
    assert_eq!(label.chars().count(), 256);
    write_label_log(&sandbox, &label);
    assert_eq!(sandbox.speakers()[0], pair("speaker_0", &label));
    let run = sandbox.run(&["meeting", "segments", &sandbox.rel(ID), "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    let run = sandbox.run(&["meeting", "refresh", &sandbox.rel(ID), "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);

    // 129 clusters is invalid for Swift, so it is corrupt here too.
    write_label_log(&sandbox, &"e\u{301}".repeat(129));
    let run = sandbox.run(&["meeting", "speakers", &sandbox.rel(ID), "--json"]);
    assert_eq!(run.code, 1);
    assert!(run.stdout.contains("invalid label"), "{}", run.stdout);
}

#[test]
fn a_split_is_validated_against_the_raw_segments_like_swift() {
    // `symmeet speaker split` and the pipeline replay check the segment id
    // against `rawSegments`. An edited transcript that dropped S3 or added a
    // segment of its own does not change what Swift accepts.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let dir = sandbox.recording(ID);
    let raw = fs::read_to_string(dir.join("segments.raw.jsonl")).unwrap();
    let mut edited: Vec<String> = raw
        .lines()
        .filter(|line| !line.contains(S3))
        .map(str::to_owned)
        .collect();
    edited.push(
        serde_json::json!({
            "schema_version": 1, "segment_id": "A9A9A9A9-0000-4000-8000-000000000009",
            "track_id": "B0B0B0B0-0000-4000-8000-0000000000B0",
            "speaker_id": "speaker_0", "start_ms": 9000, "end_ms": 9500,
            "engine_text": "Only edited.", "revision": "engine",
        })
        .to_string(),
    );
    fs::write(dir.join("segments.edited.jsonl"), edited.join("\n") + "\n").unwrap();

    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_0",
        "--segment",
        "A9A9A9A9-0000-4000-8000-000000000009",
    ]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains("A9A9A9A9"), "{}", run.stderr);
    assert!(sandbox.edit_lines().is_empty());

    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "split",
        &note,
        "speaker_0",
        "--segment",
        S3,
    ]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    // The edited transcript does not hold S3, yet the log replays everywhere.
    let run = sandbox.run(&["meeting", "segments", &note, "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
}

#[test]
fn concurrent_writers_never_write_the_same_sequence_number_or_lose_an_event() {
    // The next sequence number is computed from the log read inside the atomic
    // append, under a lock on the recording directory, so two writers cannot
    // both write N and the later rename cannot drop the earlier event.
    const WRITERS: usize = 10;
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let handles: Vec<_> = (0..WRITERS)
        .map(|index| {
            let mut command = sandbox.command();
            command.args([
                "meeting",
                "speaker",
                "label",
                note.as_str(),
                "speaker_0",
                &format!("Writer {index}"),
                "--vault",
                sandbox.vault().to_str().unwrap(),
            ]);
            std::thread::spawn(move || command.output().expect("run symdesk"))
        })
        .collect();
    for handle in handles {
        let output = handle.join().unwrap();
        assert!(output.status.success(), "{:?}", output);
    }
    let mut sequences: Vec<i64> = sandbox
        .edit_lines()
        .iter()
        .map(|line| {
            serde_json::from_str::<Value>(line).unwrap()["sequence_number"]
                .as_i64()
                .unwrap()
        })
        .collect();
    sequences.sort_unstable();
    assert_eq!(sequences, (1..=WRITERS as i64).collect::<Vec<_>>());
}

#[test]
fn mixed_label_merge_and_split_writers_keep_the_log_contiguous_and_replayable() {
    // Labels, a merge and splits race on one recording. A child may be refused
    // by validation (a merged-away speaker, a segment another writer moved), but
    // none may fail on I/O, every accepted edit holds a distinct sequence number,
    // and the whole log still replays.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let mut jobs: Vec<Vec<String>> = Vec::new();
    for round in 0..3 {
        for (speaker, label) in [
            ("speaker_0", "Alpha"),
            ("speaker_1", "Beta"),
            ("speaker_2", "Gamma"),
        ] {
            jobs.push(vec![
                "label".into(),
                note.clone(),
                speaker.into(),
                format!("{label} {round}"),
            ]);
        }
    }
    jobs.push(vec![
        "merge".into(),
        note.clone(),
        "speaker_1".into(),
        "speaker_0".into(),
    ]);
    for segment in [S1, S3] {
        jobs.push(vec![
            "split".into(),
            note.clone(),
            "speaker_0".into(),
            "--segment".into(),
            segment.into(),
        ]);
    }
    let handles: Vec<_> = jobs
        .into_iter()
        .map(|job| {
            let mut command = sandbox.command();
            command
                .args(["meeting", "speaker"])
                .args(&job)
                .args(["--vault", sandbox.vault().to_str().unwrap()]);
            std::thread::spawn(move || command.output().expect("run symdesk"))
        })
        .collect();
    let mut accepted: i64 = 0;
    for handle in handles {
        let output = handle.join().unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
        if output.status.success() {
            accepted += 1;
        } else {
            assert!(!stderr.trim().is_empty(), "refused without a reason");
            assert!(
                !stderr.contains("os error"),
                "I/O failure under concurrency: {stderr}"
            );
        }
    }
    assert!(accepted > 0, "no writer succeeded");
    let mut sequences: Vec<i64> = sandbox
        .edit_lines()
        .iter()
        .map(|line| {
            serde_json::from_str::<Value>(line).unwrap()["sequence_number"]
                .as_i64()
                .unwrap()
        })
        .collect();
    sequences.sort_unstable();
    assert_eq!(sequences, (1..=accepted).collect::<Vec<_>>());
    let run = sandbox.run(&["meeting", "speakers", &note, "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    let run = sandbox.run(&["meeting", "segments", &note, "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
}

// The lock-scope of validation is pinned deterministically in
// `speaker.rs` (`a_label_is_validated_after_the_lock_is_taken`,
// `a_split_of_a_segment_another_writer_moved_is_refused`): a real process cannot
// be observed reaching `flock`, so a test here could only sleep.

#[test]
fn concurrent_resets_and_labels_keep_the_log_contiguous_and_the_map_valid() {
    // `reset` writes two files under the lock (the derived map, then the log).
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let mut jobs: Vec<Vec<String>> = Vec::new();
    for round in 0..4 {
        jobs.push(vec![
            "label".into(),
            note.clone(),
            "speaker_0".into(),
            format!("Alpha {round}"),
        ]);
        jobs.push(vec!["reset".into(), note.clone()]);
    }
    let handles: Vec<_> = jobs
        .into_iter()
        .map(|job| {
            let mut command = sandbox.command();
            command
                .args(["meeting", "speaker"])
                .args(&job)
                .args(["--vault", sandbox.vault().to_str().unwrap()]);
            std::thread::spawn(move || command.output().expect("run symdesk"))
        })
        .collect();
    for handle in handles {
        let output = handle.join().unwrap();
        // Labels and resets never conflict: every writer is accepted.
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    let mut sequences: Vec<i64> = sandbox
        .edit_lines()
        .iter()
        .map(|line| {
            serde_json::from_str::<Value>(line).unwrap()["sequence_number"]
                .as_i64()
                .unwrap()
        })
        .collect();
    sequences.sort_unstable();
    assert_eq!(sequences, (1..=8).collect::<Vec<i64>>());
    let map: Value = serde_json::from_str(
        &fs::read_to_string(sandbox.recording(ID).join("speaker_map.json")).unwrap(),
    )
    .expect("speaker_map.json is whole JSON after concurrent resets");
    assert_eq!(map["meeting_id"], ID.to_ascii_uppercase());
    assert_eq!(map["schema_version"], 1);
    let leftovers: Vec<_> = fs::read_dir(sandbox.recording(ID))
        .unwrap()
        .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|name| name.ends_with(".tmp"))
        .collect();
    assert!(leftovers.is_empty(), "temporary files left: {leftovers:?}");
    let run = sandbox.run(&["meeting", "speakers", &note, "--json"]);
    assert_eq!(run.code, 0, "{}", run.stderr);
}

#[test]
fn a_refusal_and_a_reader_error_each_name_the_recording_at_most_once() {
    // The refusal reads as the Swift-aligned text, with no prefix; a recording
    // that cannot be read names the recording exactly once.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let run = sandbox.run(&["meeting", "speaker", "label", &note, "speaker_9", "Bob"]);
    assert_eq!(run.code, 1);
    assert_eq!(
        run.stderr.trim_end(),
        "speaker \"speaker_9\" cannot be edited: it is not a speaker of the diarization turns of this recording (turns.raw.jsonl)"
    );
    fs::write(sandbox.recording(ID).join("turns.raw.jsonl"), "{not json\n").unwrap();
    let run = sandbox.run(&["meeting", "speaker", "label", &note, "speaker_0", "Bob"]);
    assert_eq!(run.code, 1);
    let line = run.stderr.trim_end();
    assert_eq!(
        line.matches(&format!("recording {ID}:")).count(),
        1,
        "{line}"
    );
    assert!(
        line.starts_with(&format!(
            "recording {ID}: malformed turns.raw.jsonl line 1: "
        )),
        "{line}"
    );
}

#[test]
fn the_label_rule_and_the_transcript_rule_read_the_same_everywhere() {
    const RULE: &str = "1-128 characters, not blank, no control characters";
    let repo = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    for name in ["VAULT.md", "README.md"] {
        let text = fs::read_to_string(repo.join(name)).unwrap();
        assert!(text.contains(RULE), "{name} states the label rule");
        assert!(!text.contains("no line breaks"), "{name}: stale label rule");
    }
    let sandbox = Sandbox::new();
    let help = sandbox
        .run(&["meeting", "speaker", "label", "--help"])
        .stdout;
    assert!(
        help.replace('\n', " ")
            .contains("(1-128 characters, not blank, no control characters)"),
        "{help}"
    );
    let note = sandbox.imported();
    let run = sandbox.run(&[
        "meeting",
        "speaker",
        "label",
        &note,
        "speaker_0",
        "bad\ttab",
    ]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains(RULE), "{}", run.stderr);
    // Merges and splits reach the transcript, unlike `symmeet export`; labels do not.
    for words in [
        vec!["meeting", "speaker", "--help"],
        vec!["meeting", "speaker", "merge", "--help"],
        vec!["meeting", "speaker", "split", "--help"],
    ] {
        let help = sandbox.run(&words).stdout;
        let flat = help.replace('\n', " ");
        assert!(
            flat.to_lowercase().contains("unlike 'symmeet export'"),
            "{words:?}: {help}"
        );
    }
    let vault = fs::read_to_string(repo.join("VAULT.md")).unwrap();
    assert!(vault.contains("unlike `symmeet export`"));
}

#[test]
fn unknown_note_and_note_without_a_recording_are_errors_for_all_four() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let missing = "meetings/meeting-nope.md";
    // A vault note that never came from a recording: no meeting_id.
    fs::write(
        sandbox.vault().join("plain.md"),
        "---\ntitle: Plain\n---\n\nbody\n",
    )
    .unwrap();
    let all = |target: &str| -> Vec<Vec<String>> {
        let t = target.to_owned();
        vec![
            vec!["label".into(), t.clone(), "speaker_0".into(), "A".into()],
            vec![
                "merge".into(),
                t.clone(),
                "speaker_1".into(),
                "speaker_0".into(),
            ],
            vec![
                "split".into(),
                t.clone(),
                "speaker_0".into(),
                "--segment".into(),
                S1.into(),
            ],
            vec!["reset".into(), t],
        ]
    };
    for target in [missing, "plain.md"] {
        for args in all(target) {
            let mut full: Vec<&str> = vec!["meeting", "speaker"];
            full.extend(args.iter().map(String::as_str));
            let run = sandbox.run(&full);
            assert_eq!(run.code, 1, "{full:?}");
            assert!(!run.stderr.trim().is_empty(), "{full:?}");
        }
    }
    assert!(sandbox.edit_lines().is_empty());
    assert!(!sandbox.recording(ID).join("speaker_map.json").exists());

    // The note exists, the recording does not.
    fs::remove_dir_all(sandbox.store()).unwrap();
    for args in all(&note) {
        let mut full: Vec<&str> = vec!["meeting", "speaker"];
        full.extend(args.iter().map(String::as_str));
        let run = sandbox.run(&full);
        assert_eq!(run.code, 1, "{full:?}");
        assert!(run.stderr.contains(ID), "{full:?}: {}", run.stderr);
    }
    assert!(!sandbox.store().exists(), "nothing is created in the store");
}

#[test]
fn a_corrupt_edit_log_is_reported_and_left_alone() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let log = sandbox.recording(ID).join("speaker_edits.jsonl");
    fs::write(&log, "{not json}\n").unwrap();
    let run = sandbox.run(&["meeting", "speaker", "label", &note, "speaker_0", "A"]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains("speaker_edits.jsonl"), "{}", run.stderr);
    assert_eq!(fs::read(&log).unwrap(), b"{not json}\n");
}

#[test]
fn an_unfinished_or_missing_manifest_is_not_edited() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let manifest = sandbox.recording(ID).join("manifest.json");
    fs::remove_file(&manifest).unwrap();
    let run = sandbox.run(&["meeting", "speaker", "reset", &note]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains("manifest.json"), "{}", run.stderr);
    assert!(!sandbox.recording(ID).join("speaker_edits.jsonl").exists());
}

#[cfg(unix)]
#[test]
fn a_symlinked_edit_log_is_refused_and_not_followed() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let target = sandbox.root.join("elsewhere.jsonl");
    fs::write(&target, "").unwrap();
    std::os::unix::fs::symlink(&target, sandbox.recording(ID).join("speaker_edits.jsonl")).unwrap();
    let run = sandbox.run(&["meeting", "speaker", "label", &note, "speaker_0", "A"]);
    assert_eq!(run.code, 1);
    assert!(run.stderr.contains("symbolic link"), "{}", run.stderr);
    assert_eq!(fs::read(&target).unwrap(), b"");
}

// --------------------------------------------- what is (not) written, and how

#[cfg(unix)]
#[test]
fn a_symlinked_speaker_map_is_replaced_by_a_regular_file_and_its_target_is_untouched() {
    // `rename(2)` swaps the directory entry; the link is never followed.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let target = sandbox.root.join("elsewhere.json");
    fs::write(&target, b"precious").unwrap();
    let map = sandbox.recording(ID).join("speaker_map.json");
    std::os::unix::fs::symlink(&target, &map).unwrap();
    let run = sandbox.run(&["meeting", "speaker", "reset", &note]);
    assert_eq!(run.code, 0, "{}", run.stderr);
    assert_eq!(fs::read(&target).unwrap(), b"precious");
    assert!(!fs::symlink_metadata(&map).unwrap().file_type().is_symlink());
    assert_eq!(fs::read(&map).unwrap(), golden("speaker_map.empty.json"));
}

#[test]
fn only_the_edit_log_and_the_reset_map_change_and_the_write_is_atomic() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let before = snapshot_tree(&sandbox.recording(ID));
    let note_before = fs::read(sandbox.note(ID)).unwrap();
    for args in [
        vec!["label", note.as_str(), "speaker_0", "Alice"],
        vec!["merge", note.as_str(), "speaker_1", "speaker_0"],
        vec!["split", note.as_str(), "speaker_2", "--segment", S4],
    ] {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        assert_eq!(sandbox.run(&full).code, 0, "{args:?}");
    }
    let after = snapshot_tree(&sandbox.recording(ID));
    let changed: Vec<&String> = after
        .keys()
        .filter(|key| before.get(*key) != after.get(*key))
        .collect();
    assert_eq!(
        changed,
        ["speaker_edits.jsonl"],
        "label/merge/split write the log only"
    );
    assert!(
        after.keys().all(|key| !key.contains(".tmp")),
        "no temporary file is left: {:?}",
        after.keys()
    );

    assert_eq!(sandbox.run(&["meeting", "speaker", "reset", &note]).code, 0);
    let after = snapshot_tree(&sandbox.recording(ID));
    let changed: Vec<&String> = after
        .keys()
        .filter(|key| before.get(*key) != after.get(*key))
        .collect();
    assert_eq!(changed, ["speaker_edits.jsonl", "speaker_map.json"]);
    for kept in [
        "manifest.json",
        "audio.m4a",
        "segments.raw.jsonl",
        "turns.raw.jsonl",
    ] {
        assert_eq!(before[kept], after[kept], "{kept} is evidence and stays");
    }
    assert!(after.keys().all(|key| !key.contains(".tmp")));
    assert_eq!(
        fs::read(sandbox.note(ID)).unwrap(),
        note_before,
        "the commands never write the vault note; the app runs refresh --apply"
    );
}

#[cfg(unix)]
#[test]
fn the_edit_log_and_map_are_owner_only_like_the_swift_atomic_writer() {
    use std::os::unix::fs::PermissionsExt;
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    assert_eq!(
        sandbox
            .run(&["meeting", "speaker", "label", &note, "speaker_0", "A"])
            .code,
        0
    );
    assert_eq!(sandbox.run(&["meeting", "speaker", "reset", &note]).code, 0);
    for file in ["speaker_edits.jsonl", "speaker_map.json"] {
        let mode = fs::metadata(sandbox.recording(ID).join(file))
            .unwrap()
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o600, "{file}");
    }
}

#[test]
fn import_after_edits_uses_the_edited_speakers() {
    let sandbox = Sandbox::new();
    sandbox.record();
    // Edit before any note exists: `meeting import` needs none of the vault.
    let log = sandbox.recording(ID).join("speaker_edits.jsonl");
    let event = serde_json::json!({
        "schema_version": 1, "event_id": "E0E0E0E0-0000-4000-8000-0000000000E0",
        "meeting_id": ID.to_ascii_uppercase(), "kind": "merge",
        "speaker_id": "speaker_1", "target_id": "speaker_0",
        "sequence_number": 1, "occurred_at": "2025-03-04T09:31:00Z",
    });
    fs::write(&log, format!("{event}\n")).unwrap();
    assert_eq!(sandbox.run(&["meeting", "import", ID]).code, 0);
    let note = fs::read_to_string(sandbox.note(ID)).unwrap();
    assert!(note.contains("**speaker_0** [00:00:02.000 - 00:00:04.000]"));
    assert!(!note.contains("speaker_1"), "{note}");
}

// ----------------------------------------------------------- usage and help

#[test]
fn wrong_argument_counts_and_unknown_words_are_usage_errors() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let before = snapshot_tree(&sandbox.store());
    let cases: Vec<(Vec<&str>, &str)> = vec![
        (
            vec!["label", &note, "speaker_0"],
            "accepts 3 arg(s), received 2",
        ),
        (
            vec!["label", &note, "speaker_0", "A", "extra"],
            "accepts 3 arg(s), received 4",
        ),
        (
            vec!["merge", &note, "speaker_1"],
            "accepts 3 arg(s), received 2",
        ),
        (vec!["split", &note], "accepts 2 arg(s), received 1"),
        (vec!["reset"], "accepts 1 arg(s), received 0"),
        (
            vec!["reset", &note, "extra"],
            "accepts 1 arg(s), received 2",
        ),
        (
            vec!["bogus"],
            "unknown command \"bogus\" for \"symdesk meeting speaker\"",
        ),
        (
            vec!["reset", &note, "--segment", S1],
            "unknown flag: --segment",
        ),
        (
            vec!["label", &note, "speaker_0", "A", "--apply"],
            "unknown flag: --apply",
        ),
    ];
    for (args, needle) in cases {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        let run = sandbox.run(&full);
        assert_eq!(run.code, 1, "{args:?}");
        assert_eq!(run.stdout, "", "{args:?}");
        assert!(run.stderr.contains(needle), "{args:?}: {}", run.stderr);
    }
    assert_eq!(snapshot_tree(&sandbox.store()), before);
}

#[test]
fn help_lists_the_four_subcommands_and_each_has_its_own_usage() {
    let sandbox = Sandbox::new();
    let group = sandbox.run(&["meeting", "speaker", "--help"]);
    assert_eq!(group.code, 0);
    for name in ["label", "merge", "split", "reset"] {
        assert!(
            group.stdout.contains(&format!("  {name} ")),
            "{}",
            group.stdout
        );
        let usage = sandbox.run(&["meeting", "speaker", name, "--help"]);
        assert_eq!(usage.code, 0, "{name}");
        assert!(
            usage
                .stdout
                .contains(&format!("symdesk meeting speaker {name} ")),
            "{}",
            usage.stdout
        );
        let by_help = sandbox.run(&["help", "meeting", "speaker", name]);
        assert_eq!(by_help.stdout, usage.stdout, "{name}");
    }
    assert!(
        sandbox
            .run(&["meeting", "speaker", "split", "--help"])
            .stdout
            .contains("--segment")
    );
    // Without a subcommand the group answers with its own help.
    let bare = sandbox.run(&["meeting", "speaker"]);
    assert_eq!(bare.code, 0);
    assert_eq!(bare.stdout, group.stdout);
    // The `meeting` document lists the group.
    let meeting = sandbox.run(&["meeting", "--help"]);
    assert!(meeting.stdout.contains("  speaker "), "{}", meeting.stdout);
}

// ----------------------------------------------- the Swift caller's contract

#[test]
fn every_json_answer_decodes_as_a_string_to_string_map() {
    // `DeskCore.meetingSpeaker*`: `runDecoding([String: String].self, ...)`.
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    for args in [
        vec!["label", note.as_str(), "speaker_0", "Alice"],
        vec!["merge", note.as_str(), "speaker_1", "speaker_0"],
        vec!["split", note.as_str(), "speaker_0", "--segment", S3],
        vec!["reset", note.as_str()],
    ] {
        let mut full = vec!["meeting", "speaker"];
        full.extend(&args);
        full.push("--json");
        let run = sandbox.run(&full);
        assert_eq!(run.code, 0, "{args:?}: {}", run.stderr);
        assert!(run.stdout.ends_with('\n'));
        let value = run.json();
        assert_flat_strings(&value);
        assert_eq!(value["path"], note.as_str());
        assert_eq!(value["meeting_id"], ID);
        assert!(
            value["sequence_number"]
                .as_str()
                .unwrap()
                .parse::<u32>()
                .is_ok()
        );
    }
}

#[test]
fn the_global_flags_may_come_before_the_command_like_the_app_passes_them() {
    let sandbox = Sandbox::new();
    let note = sandbox.imported();
    let vault = sandbox.vault();
    let output = sandbox
        .command()
        .args([
            "--vault",
            vault.to_str().unwrap(),
            "--json",
            "meeting",
            "speaker",
            "label",
            &note,
            "speaker_1",
            "Bob",
        ])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(0));
    assert_eq!(sandbox.speakers()[1], pair("speaker_1", "Bob"));
}
