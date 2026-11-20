//! `symdesk meeting speaker label|merge|split|reset` (issue #1404, package D3c):
//! the speaker corrections of the Desktop app, written into the Meet store the
//! way the Swift speaker editor writes them.
//!
//! What is mirrored, and from where:
//!
//! * the event: `SpeakerEditEvent` (`SymMeetCore/Speakers/SpeakerMap.swift`),
//!   encoded as `ContractCodec.encoder()` does (compact, sorted keys, upper-case
//!   UUIDs, ISO-8601 without fractional seconds, `/` escaped as `\/`);
//! * its validation: `SpeakerEditor.validateLabel|validateMerge|validateSplit`
//!   and `SpeakerEditor.replay` (`Speakers/SpeakerEditor.swift`), plus the
//!   `symmeet speaker` command that called them
//!   (`symmeet/Commands/SpeakerCommand.swift`): the next sequence number is the
//!   highest one in the log plus one;
//! * the write: `MeetingStore.appendSpeakerEdit` reads `speaker_edits.jsonl`,
//!   appends one line and replaces the file through `AtomicFileWriter` (a `0600`
//!   temporary file `.<name>.<UUID>.tmp` in the same directory, fsync, rename,
//!   fsync of the directory). `label`, `merge` and `split` write nothing else;
//!   `reset` additionally writes the empty derived `SpeakerMap`
//!   (`speaker_map.json`, `MeetingStore.writeSpeakerMap`).
//!   Unlike Swift the read-modify-write runs under an exclusive lock on the
//!   recording directory, so concurrent `symdesk` writers get distinct sequence
//!   numbers and lose no event (see `commit`).
//!
//! The recording's manifest, segments, turns and audio are never opened for
//! writing and the vault note is not touched: the app follows every correction
//! with `meeting refresh --apply` and re-reads `meeting segments` and
//! `meeting speakers` (`MeetingReviewModel.performSpeakerAction`).
//!
//! Stricter than Swift, never looser (so a log written here replays in Swift):
//! only the speakers of `turns.raw.jsonl` can be edited, exactly the set
//! `symmeet speaker` and the pipeline replay validate against
//! (`SpeakerCommand.swift`, `PostRecordingPipeline.runProjection`). A speaker
//! that only the segments name (`speaker_unknown`, which `SpeakerAligner` gives
//! a segment no turn covers) and the `speaker_split_*` ids a split creates are
//! listed by `meeting speakers` but refused here, because the Swift replay would
//! throw `speakerNotFound` on them and poison the log. A speaker that was merged
//! away is edited through the speaker it lives on as, and a split segment must
//! currently belong to the named speaker.
use std::{collections::BTreeMap, io::Write, path::Path, process::ExitCode};

use cap_std::fs::{Dir, OpenOptions};
use serde::Serialize;
use time::OffsetDateTime;

use super::{
    EditEvent, Edits, Invocation, SegmentRecord, load_edits, load_recording, meetings_dir,
    note_recording, parse_edit_log, replay, rfc3339, segment_ids, split_speaker_id, uuid_text,
};
use crate::{write_go_json, write_stdout};

const EDITS_FILE: &str = "speaker_edits.jsonl";
const MAP_FILE: &str = "speaker_map.json";
/// `SpeakerEditor.maxLabelLength`. Swift counts grapheme clusters; the writer
/// counts scalars (never more clusters than scalars), so it is stricter and a
/// label written here is always valid in Swift. The reader replay counts
/// clusters like Swift and so accepts every label Swift wrote.
const MAX_LABEL: usize = 128;
/// The label rule as every document words it.
const MAX_LABEL_RULE: &str = "1-128 characters, not blank, no control characters";

/// The event as `SpeakerEditEvent.encode(to:)` writes it. Fields are declared
/// in the order `JSONEncoder.sortedKeys` prints them.
#[derive(Serialize)]
struct Event<'a> {
    event_id: String,
    kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    label: Option<&'a str>,
    meeting_id: String,
    occurred_at: String,
    schema_version: u8,
    #[serde(skip_serializing_if = "Option::is_none")]
    segment_id: Option<&'a str>,
    sequence_number: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    speaker_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    target_id: Option<&'a str>,
}

/// What one command asks for, validated against the recording.
enum Edit {
    Label { speaker: String, label: String },
    Merge { from: String, into: String },
    Split { speaker: String, segment: String },
    Reset,
}

pub(super) fn run(inv: &Invocation, root: &Path, json: bool) -> Result<ExitCode, String> {
    let note = inv.positionals.first().map_or("", String::as_str);
    let arg = |index: usize| inv.positionals[index].clone();
    let request = match inv.sub {
        "label" => Edit::Label {
            speaker: arg(1),
            label: arg(2),
        },
        "merge" => Edit::Merge {
            from: arg(1),
            into: arg(2),
        },
        "split" => Edit::Split {
            speaker: arg(1),
            segment: inv.segment.clone().unwrap_or_default(),
        },
        _ => Edit::Reset,
    };
    let (_, id) = note_recording(root, note)?;
    let recording = load_recording(&id)?;
    let meeting = id.to_ascii_uppercase();
    let location = meetings_dir()?.map_or_else(
        || id.clone(),
        |meetings| meetings.join(&id).display().to_string(),
    );
    let (sequence, done) = commit(&recording.dir, &location, &request, &id, &meeting).map_err(
        |failure| match failure {
            // A refusal reads as it always did; the other failures name the recording.
            Failure::Refused(message) => message,
            Failure::Recording(message) => format!("recording {id}: {message}"),
        },
    )?;

    let mut answer: BTreeMap<&str, String> = BTreeMap::new();
    answer.insert("path", note.to_owned());
    answer.insert("meeting_id", id.clone());
    answer.insert("sequence_number", sequence.to_string());
    answer.insert("status", done.status.to_owned());
    for (key, value) in done.fields {
        answer.insert(key, value);
    }
    if json {
        return Ok(write_go_json(&answer));
    }
    Ok(write_stdout(format!("{}\n", done.text)))
}

/// The validated event and what to tell the caller about it.
struct Done {
    status: &'static str,
    fields: Vec<(&'static str, String)>,
    text: String,
}

struct Planned {
    kind: &'static str,
    speaker: Option<String>,
    label: Option<String>,
    target: Option<String>,
    segment: Option<String>,
}

fn quote(value: &str) -> String {
    format!("{value:?}")
}

fn not_found(speaker: &str) -> String {
    format!(
        "speaker {} cannot be edited: it is not a speaker of the diarization turns of this recording (turns.raw.jsonl)",
        quote(speaker)
    )
}

/// `SpeakerEditor.validate*`, then the extra checks that keep the log replayable.
fn plan<'a>(request: &Edit, edits: &'a Edits, id: &str) -> Result<(Planned, Done), String> {
    let known = |speaker: &str| -> Result<(), String> {
        if !edits.turn_speakers.contains(speaker) {
            return Err(not_found(speaker));
        }
        Ok(())
    };
    let alive = |speaker: &str| -> Result<(), String> {
        match edits.state.merged_into(speaker) {
            Some(target) => Err(format!(
                "speaker {} was merged into {}; edit {} instead",
                quote(speaker),
                quote(target),
                quote(target)
            )),
            None => Ok(()),
        }
    };
    match request {
        Edit::Label { speaker, label } => {
            known(speaker)?;
            validate_label(label)?;
            alive(speaker)?;
            Ok((
                Planned {
                    kind: "label",
                    speaker: Some(speaker.clone()),
                    label: Some(label.clone()),
                    target: None,
                    segment: None,
                },
                Done {
                    status: "labeled",
                    fields: vec![("speaker_id", speaker.clone()), ("label", label.clone())],
                    text: format!("Labeled {speaker} as '{label}'."),
                },
            ))
        }
        Edit::Merge { from, into } => {
            if from == into {
                return Err(format!("cannot merge speaker {} into itself", quote(from)));
            }
            known(from)?;
            known(into)?;
            alive(from)?;
            alive(into)?;
            Ok((
                Planned {
                    kind: "merge",
                    speaker: Some(from.clone()),
                    label: None,
                    target: Some(into.clone()),
                    segment: None,
                },
                Done {
                    status: "merged",
                    fields: vec![
                        ("from_speaker_id", from.clone()),
                        ("to_speaker_id", into.clone()),
                    ],
                    text: format!("Merged {from} into {into}."),
                },
            ))
        }
        Edit::Split { speaker, segment } => {
            let Some(uuid) = uuid_text(segment) else {
                return Err(format!("invalid segment UUID: {}", quote(segment)));
            };
            let uuid = uuid.to_ascii_uppercase();
            known(speaker)?;
            // Swift checks the id against `rawSegments`; the owner is read from
            // the transcript the panel shows when it still holds the segment.
            let find = |list: &'a [SegmentRecord]| -> Option<&'a SegmentRecord> {
                list.iter().find(|candidate| candidate.segment_id.0 == uuid)
            };
            let Some(found) = find(&edits.raw_segments)
                .and(find(&edits.segments).or_else(|| find(&edits.raw_segments)))
            else {
                return Err(format!(
                    "segment {} does not exist in this recording",
                    quote(&uuid)
                ));
            };
            alive(speaker)?;
            let current = edits.speaker_of(found);
            if &current != speaker {
                return Err(format!(
                    "segment {} belongs to speaker {}, not {}",
                    quote(&uuid),
                    quote(&current),
                    quote(speaker)
                ));
            }
            Ok((
                Planned {
                    kind: "split",
                    speaker: Some(speaker.clone()),
                    label: None,
                    target: None,
                    segment: Some(uuid.clone()),
                },
                Done {
                    status: "split",
                    fields: vec![
                        ("speaker_id", speaker.clone()),
                        ("segment_id", uuid.clone()),
                        ("new_speaker_id", split_speaker_id(&uuid)),
                    ],
                    text: format!("Split segment {uuid} from {speaker}."),
                },
            ))
        }
        Edit::Reset => Ok((
            Planned {
                kind: "reset",
                speaker: None,
                label: None,
                target: None,
                segment: None,
            },
            Done {
                status: "reset",
                fields: Vec::new(),
                text: format!("Reset all speaker edits for {id}."),
            },
        )),
    }
}

/// `SpeakerEditor.validateLabel`, plus no blank label and no control character
/// (a label is written into notes and lists). The rule is worded the same in
/// VAULT.md, README.md, the help texts and this message.
fn validate_label(label: &str) -> Result<(), String> {
    if label.is_empty()
        || label.chars().count() > MAX_LABEL
        || label.trim().is_empty()
        || label.chars().any(char::is_control)
    {
        return Err(format!(
            "invalid speaker label {}: a label is {MAX_LABEL_RULE}",
            quote(label)
        ));
    }
    Ok(())
}

/// `ContractCodec.encoder()` for a `SpeakerEditEvent`, one line.
fn encode_event(planned: &Planned, meeting: &str, sequence: i64) -> Result<String, String> {
    let event = Event {
        event_id: new_uuid()?,
        kind: planned.kind,
        label: planned.label.as_deref(),
        meeting_id: meeting.to_owned(),
        occurred_at: rfc3339(OffsetDateTime::now_utc()),
        schema_version: 1,
        segment_id: planned.segment.as_deref(),
        sequence_number: sequence,
        speaker_id: planned.speaker.as_deref(),
        target_id: planned.target.as_deref(),
    };
    let line = serde_json::to_string(&event).map_err(|error| error.to_string())?;
    // Foundation escapes the solidus; the only `/` in this line is inside a string.
    Ok(line.replace('/', "\\/"))
}

fn parse_event(line: &str) -> Result<EditEvent, String> {
    serde_json::from_str(line).map_err(|error| format!("internal error: bad edit event: {error}"))
}

/// `UUID().uuidString`: a random version 4 UUID, upper case.
fn new_uuid() -> Result<String, String> {
    let mut bytes = [0_u8; 16];
    random_bytes(&mut bytes)?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|byte| format!("{byte:02X}")).collect();
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    ))
}

fn random_bytes(buffer: &mut [u8]) -> Result<(), String> {
    use std::io::Read;
    std::fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(buffer))
        .map_err(|error| format!("cannot create an edit event id: {error}"))
}

/// `SpeakerMap(meetingID:)` through `ContractCodec.encoder(prettyPrinted: true)`
/// (`MeetingStore.writeSpeakerMap`), without a trailing newline. Foundation
/// prints an empty container as `{` LF LF `  }`, and `split_segments` is a
/// `[UUID: String]`, which Codable encodes as an array (`[` LF LF `  ]`): a
/// `{}` there is not decodable by Swift. Pinned byte for byte against the
/// Swift-generated golden `tests/data/meeting_speaker/speaker_map.empty.json`.
fn empty_map(meeting: &str) -> String {
    format!(
        "{{\n  \"labels\" : {{\n\n  }},\n  \"last_edit_sequence\" : 0,\n  \"meeting_id\" : \"{meeting}\",\n  \"merged_speakers\" : {{\n\n  }},\n  \"schema_version\" : 1,\n  \"split_segments\" : [\n\n  ]\n}}"
    )
}

/// Why [`commit`] wrote nothing.
#[derive(Debug)]
enum Failure {
    /// The edit itself is refused (`plan`): the message stands alone.
    Refused(String),
    /// The recording could not be read, locked or written: [`run`] prefixes the
    /// message with `recording <id>:`, exactly once.
    Recording(String),
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        Self::Recording(message)
    }
}

/// Test-only seams in [`commit`], so a test can land another writer's change at
/// a chosen point without sleeping.
#[cfg(test)]
#[derive(Default)]
struct Seams {
    /// Runs right before `commit` takes the lock.
    before_lock: Option<Box<dyn FnOnce()>>,
    /// Runs after the log was read and the edit validated, before it is written.
    after_validation: Option<Box<dyn FnOnce()>>,
}

#[cfg(test)]
thread_local! {
    static SEAMS: std::cell::RefCell<Seams> = std::cell::RefCell::new(Seams::default());
}

/// `MeetingStore.appendSpeakerEdit`: the whole log is read, one line is added and
/// the file is replaced atomically. Everything that depends on the log happens
/// here, under an exclusive lock on the recording directory (another `symdesk`
/// writer waits; Swift takes no lock): the validation of the edit against the
/// recording and the log, the next sequence number (the highest one in the log
/// plus one), and the check that the log still replays with the new event,
/// whatever hand edits it has. `speaker_edits.jsonl` is read once: those bytes
/// are what the edit is validated against and what the new line is appended to
/// (`Edits::log`), so a change another process makes in between cannot be
/// validated against one state and written onto another. Two `symdesk` writers
/// therefore never write the same number, and the later rename cannot drop the
/// earlier event. `location` names the locked directory in the error. Returns the
/// sequence number written and what to tell the caller.
fn commit(
    dir: &Dir,
    location: &str,
    request: &Edit,
    id: &str,
    meeting: &str,
) -> Result<(i64, Done), Failure> {
    #[cfg(test)]
    if let Some(hook) = SEAMS.with(|seams| seams.borrow_mut().before_lock.take()) {
        hook();
    }
    let lock = dir
        .open(".")
        .map_err(|error| format!("cannot open the recording directory {location}: {error}"))?
        .into_std();
    lock.lock().map_err(|error| {
        format!("cannot lock the recording directory {location} (the lock is on the directory itself): {error}")
    })?;
    // Held until this function returns; closing the descriptor unlocks it.
    let _lock = lock;

    // Validation reads the log and the recording, so it runs under the lock too.
    // A check made on a snapshot taken before the lock could pass for a merged
    // speaker or a segment another writer has just moved. A reader error is a
    // recording failure (`run` names the recording once); `plan` refuses.
    let edits = load_edits(dir)?;
    let (planned, done) = plan(request, &edits, id).map_err(Failure::Refused)?;
    #[cfg(test)]
    if let Some(hook) = SEAMS.with(|seams| seams.borrow_mut().after_validation.take()) {
        hook();
    }
    let turn_speakers = &edits.turn_speakers;
    let segments = &segment_ids(&edits.raw_segments);

    // The bytes `plan` validated against, not a second read of the file.
    let mut log = edits.log.clone();
    let mut events = parse_edit_log(&log)?;
    let sequence = events
        .iter()
        .map(|event| event.sequence_number)
        .max()
        .unwrap_or(0)
        + 1;
    let line = encode_event(&planned, meeting, sequence)?;
    events.push(parse_event(&line)?);
    replay(&events, turn_speakers, segments)?;

    if planned.kind == "reset" {
        // The derived map first: the log stays the source of truth, and an
        // error between the two writes leaves it untouched. (Swift writes the
        // log first; the map is a projection that replay recreates.)
        write_atomic(dir, MAP_FILE, empty_map(meeting).as_bytes())?;
    }
    if log.last().is_some_and(|byte| *byte != b'\n') {
        log.push(b'\n');
    }
    log.extend_from_slice(line.as_bytes());
    log.push(b'\n');
    write_atomic(dir, EDITS_FILE, &log)?;
    Ok((sequence, done))
}

/// `AtomicFileWriter.write`: `0600` temporary file next to the target, fsync,
/// rename over it, fsync of the directory. The temporary file never outlives an
/// error.
///
/// Swift's `MeetingStore.requireSafePath` refuses a symlinked `speaker_map.json`
/// before writing. This writer needs no such check: `rename(2)` replaces the
/// directory entry itself, so a symlink at `name` is swapped for the new regular
/// file and never followed, and nothing it pointed to is touched. The temporary
/// name is a fresh UUID and is created with `create_new` through the capability
/// handle of the (already symlink-checked) recording directory, so it cannot be
/// pre-planted. A symlinked `speaker_edits.jsonl` is refused earlier, because
/// that file is read before it is replaced (`read_member`).
fn write_atomic(dir: &Dir, name: &str, data: &[u8]) -> Result<(), String> {
    let temporary = format!(".{name}.{}.tmp", new_uuid()?);
    // Each failing step names the file it acted on: the temporary file for
    // create/write/sync, the destination pair for the rename.
    let step = |operation: &str, path: &str, error: std::io::Error| {
        format!("cannot {operation} {path}: {error}")
    };
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    // A failed create made nothing, so there is nothing to remove: the cleanup
    // below only ever deletes a file this call created.
    let mut file = dir
        .open_with(&temporary, &options)
        .map_err(|error| step("create", &temporary, error))?;
    let result = (|| -> Result<(), String> {
        file.write_all(data)
            .map_err(|error| step("write", &temporary, error))?;
        file.sync_all()
            .map_err(|error| step("sync", &temporary, error))?;
        Ok(())
    })();
    drop(file);
    let result = result.and_then(|()| {
        dir.rename(&temporary, dir, name)
            .map_err(|error| format!("cannot rename {temporary} to {name}: {error}"))
    });
    match result {
        Ok(()) => {
            // Best effort, like the durability of the rename itself.
            let _ = dir.open(".").and_then(|handle| handle.sync_all());
            Ok(())
        }
        Err(message) => {
            let _ = dir.remove_file(&temporary);
            Err(message)
        }
    }
}

/// `commit` against a recording on disk, with another writer landing a change at
/// a chosen point (`Seams`) instead of a sleep: every ordering below is forced,
/// not raced.
#[cfg(test)]
mod tests {
    use std::{
        fs,
        path::{Path, PathBuf},
        sync::{
            atomic::{AtomicUsize, Ordering},
            mpsc,
        },
        time::{SystemTime, UNIX_EPOCH},
    };

    use cap_std::{ambient_authority, fs::Dir};

    use super::{Edit, Failure, SEAMS, commit};

    const MEETING: &str = "3C3C3C3C-0000-4000-8000-00000000D3C1";
    const TRACK: &str = "B0B0B0B0-0000-4000-8000-0000000000B0";
    const S1: &str = "A1A1A1A1-0000-4000-8000-000000000001"; // speaker_0
    const S2: &str = "A2A2A2A2-0000-4000-8000-000000000002"; // speaker_1

    struct Scratch(PathBuf);

    impl Scratch {
        /// A recording with the two diarization speakers `speaker_0`, `speaker_1`
        /// and one segment each; no edit log.
        fn recording() -> Self {
            static NEXT: AtomicUsize = AtomicUsize::new(0);
            let root = std::env::temp_dir().join(format!(
                "symdesk-speaker-unit-{}-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed),
                SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            fs::create_dir_all(&root).unwrap();
            let segment = |id: &str, speaker: &str, start: i64| {
                serde_json::json!({
                    "schema_version": 1, "segment_id": id, "track_id": TRACK,
                    "speaker_id": speaker, "start_ms": start, "end_ms": start + 2000,
                    "engine_text": "text", "revision": "engine",
                })
                .to_string()
            };
            let turn = |n: u32, speaker: &str, start: i64| {
                serde_json::json!({
                    "schema_version": 1,
                    "turn_id": format!("D0D0D0D0-0000-4000-8000-00000000000{n}"),
                    "speaker_id": speaker, "start_ms": start, "end_ms": start + 2000,
                    "confidence": 0.9, "is_overlapping": false, "provenance": "engine",
                })
                .to_string()
            };
            fs::write(
                root.join("segments.raw.jsonl"),
                format!(
                    "{}\n{}\n",
                    segment(S1, "speaker_0", 0),
                    segment(S2, "speaker_1", 2000)
                ),
            )
            .unwrap();
            fs::write(
                root.join("turns.raw.jsonl"),
                format!(
                    "{}\n{}\n",
                    turn(1, "speaker_0", 0),
                    turn(2, "speaker_1", 2000)
                ),
            )
            .unwrap();
            Self(root)
        }

        fn path(&self) -> &Path {
            &self.0
        }

        fn log(&self) -> String {
            fs::read_to_string(self.0.join("speaker_edits.jsonl")).unwrap_or_default()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    /// An event line another writer appends (`MeetingStore`-shaped, sorted keys).
    fn foreign_event(kind: &str, fields: &str) -> String {
        format!(
            "{{\"event_id\":\"B1B1B1B1-0000-4000-8000-000000000001\",\"kind\":\"{kind}\",\"meeting_id\":\"{MEETING}\",\"occurred_at\":\"2026-11-20T10:00:00Z\",\"schema_version\":1,\"sequence_number\":1,{fields}}}\n"
        )
    }

    fn run_commit(path: &Path, request: &Edit) -> Result<i64, Failure> {
        let dir = Dir::open_ambient_dir(path, ambient_authority()).unwrap();
        commit(&dir, &path.display().to_string(), request, "id", MEETING)
            .map(|(sequence, _)| sequence)
    }

    fn label(speaker: &str) -> Edit {
        Edit::Label {
            speaker: speaker.to_owned(),
            label: "Bob".to_owned(),
        }
    }

    /// Holds the recording lock, lets `commit` run on its own thread up to the
    /// moment it would take the lock, lands `other` in the log, then releases the
    /// lock. Whatever `commit` validated, it must have validated after `other`.
    fn commit_after_other_writer(request: Edit, other: &str) -> (Result<i64, Failure>, Scratch) {
        let scratch = Scratch::recording();
        let held = fs::File::open(scratch.path()).unwrap();
        held.lock().unwrap();
        let (reached, wait) = mpsc::channel();
        let path = scratch.path().to_owned();
        let worker = std::thread::spawn(move || {
            SEAMS.with(|seams| {
                seams.borrow_mut().before_lock = Some(Box::new(move || reached.send(()).unwrap()));
            });
            run_commit(&path, &request)
        });
        // `commit` has validated nothing yet when it signals; it takes the lock
        // only after this thread unlocks, below.
        wait.recv().unwrap();
        fs::write(scratch.path().join("speaker_edits.jsonl"), other).unwrap();
        held.unlock().unwrap();
        (worker.join().unwrap(), scratch)
    }

    #[test]
    fn a_label_is_validated_after_the_lock_is_taken() {
        let merge = foreign_event(
            "merge",
            "\"speaker_id\":\"speaker_1\",\"target_id\":\"speaker_0\"",
        );
        let (result, scratch) = commit_after_other_writer(label("speaker_1"), &merge);
        match result {
            Err(Failure::Refused(message)) => assert_eq!(
                message,
                "speaker \"speaker_1\" was merged into \"speaker_0\"; edit \"speaker_0\" instead"
            ),
            other => panic!("a label for a merged speaker was accepted: {other:?}"),
        }
        assert_eq!(scratch.log(), merge, "the refused label wrote nothing");
    }

    #[test]
    fn a_split_of_a_segment_another_writer_moved_is_refused() {
        let moved = foreign_event(
            "split",
            &format!("\"segment_id\":\"{S1}\",\"speaker_id\":\"speaker_0\""),
        );
        let split = Edit::Split {
            speaker: "speaker_0".to_owned(),
            segment: S1.to_owned(),
        };
        let (result, scratch) = commit_after_other_writer(split, &moved);
        match result {
            Err(Failure::Refused(message)) => assert!(
                message.contains("belongs to speaker") && message.contains("not \"speaker_0\""),
                "{message}"
            ),
            other => panic!("a split of a moved segment was accepted: {other:?}"),
        }
        assert_eq!(scratch.log(), moved, "the refused split wrote nothing");
    }

    #[test]
    fn validation_and_the_append_use_one_snapshot_of_the_log() {
        // The log changes after the edit was validated and before it is written
        // (Swift appends without the lock). The write must be the validated
        // snapshot plus the new event; if it were built from a second read it
        // would carry the merge and a label for the speaker that merge removed.
        let scratch = Scratch::recording();
        let merge = foreign_event(
            "merge",
            "\"speaker_id\":\"speaker_1\",\"target_id\":\"speaker_0\"",
        );
        let log = scratch.path().join("speaker_edits.jsonl");
        SEAMS.with(|seams| {
            seams.borrow_mut().after_validation =
                Some(Box::new(move || fs::write(log, merge).unwrap()));
        });
        let sequence = run_commit(scratch.path(), &label("speaker_1")).expect("label is valid");
        assert_eq!(sequence, 1, "the number comes from the validated snapshot");
        let written = scratch.log();
        assert_eq!(written.lines().count(), 1, "{written}");
        assert!(
            written.contains("\"kind\":\"label\"") && !written.contains("\"kind\":\"merge\""),
            "the log mixes two snapshots: {written}"
        );
    }

    #[test]
    fn a_reader_error_is_a_recording_failure_not_a_refusal() {
        // `run` prefixes `recording <id>:` to `Failure::Recording` once; a refusal
        // reaches the caller as written.
        let scratch = Scratch::recording();
        fs::write(scratch.path().join("turns.raw.jsonl"), "{not json\n").unwrap();
        match run_commit(scratch.path(), &label("speaker_0")) {
            Err(Failure::Recording(message)) => {
                assert!(
                    message.starts_with("malformed turns.raw.jsonl line 1"),
                    "{message}"
                );
                assert!(!message.contains("recording "), "{message}");
            }
            other => panic!("{other:?}"),
        }
    }
}
