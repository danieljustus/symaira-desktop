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
    EditEvent, Edits, Invocation, LOG_LIMIT, SegmentRecord, load_edits, load_recording,
    note_recording, parse_edit_log, read_member, replay, rfc3339, segment_ids, split_speaker_id,
    uuid_text,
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
    let (sequence, done) = commit(&recording.dir, &request, &id, &meeting)
        .map_err(|error| format!("recording {id}: {error}"))?;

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

/// `MeetingStore.appendSpeakerEdit`: the whole log is read, one line is added and
/// the file is replaced atomically. Everything that depends on the log happens
/// here, on the bytes read under an exclusive lock on the recording directory
/// (another `symdesk` writer waits; Swift takes no lock): the next sequence
/// number (the highest one in the log plus one), and the check that the log
/// still replays with the new event, whatever hand edits it has. Two writers
/// therefore never write the same number, and the later rename cannot drop the
/// earlier event. Returns the sequence number written.
fn commit(dir: &Dir, request: &Edit, id: &str, meeting: &str) -> Result<(i64, Done), String> {
    let lock = dir
        .open(".")
        .map_err(|error| format!("cannot open the recording directory: {error}"))?
        .into_std();
    lock.lock()
        .map_err(|error| format!("cannot lock the recording directory: {error}"))?;
    // Held until this function returns; closing the descriptor unlocks it.
    let _lock = lock;

    // Validation reads the log and the recording, so it runs under the lock too.
    // A check made on a snapshot taken before the lock could pass for a merged
    // speaker or a segment another writer has just moved.
    let edits = load_edits(dir).map_err(|error| format!("recording {id}: {error}"))?;
    let (planned, done) = plan(request, &edits, id)?;
    let turn_speakers = &edits.turn_speakers;
    let segments = &segment_ids(&edits.raw_segments);

    let mut log = read_member(dir, EDITS_FILE, LOG_LIMIT)?.unwrap_or_default();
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
    let result = (|| -> Result<(), String> {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = dir
            .open_with(&temporary, &options)
            .map_err(|error| step("create", &temporary, error))?;
        file.write_all(data)
            .map_err(|error| step("write", &temporary, error))?;
        file.sync_all()
            .map_err(|error| step("sync", &temporary, error))?;
        drop(file);
        dir.rename(&temporary, dir, name)
            .map_err(|error| format!("cannot rename {temporary} to {name}: {error}"))
    })();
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
