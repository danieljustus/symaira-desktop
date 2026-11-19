// Shared by the MCP replays that compare against a recorded full catalog
// (docs/rust-port/mcp-additions.md): the recording is never edited, the
// expectation is "recorded catalog + declared additions". Everything that is not
// a recorded full catalog stays byte-strict.
#![allow(dead_code)]

#[path = "../../src/mcp/additions.rs"]
pub mod additions;

use serde_json::Value;

const RECORDED_READ_ONLY: &str = include_str!("../../src/mcp/assets/tools-read-only.json");
const RECORDED_READ_WRITE: &str = include_str!("../../src/mcp/assets/tools-read-write.json");

fn recorded(allow_write: bool) -> &'static str {
    if allow_write {
        RECORDED_READ_WRITE
    } else {
        RECORDED_READ_ONLY
    }
    .trim_end()
}

/// A recorded stdout transcript with every full recorded catalog replaced by the
/// catalog plus the declared additions, and the `Content-Length` of a rewritten
/// frame recomputed. Returns the text and the number of catalogs replaced; a
/// transcript without a recorded catalog comes back byte for byte.
pub fn with_additions(stdout: &str, allow_write: bool) -> (String, usize) {
    let recorded = recorded(allow_write);
    let composed = additions::tools_list(allow_write).expect("compose the catalog");
    let count = stdout.matches(recorded).count();
    if count == 0 {
        return (stdout.to_owned(), 0);
    }
    if !stdout.starts_with("Content-Length: ") {
        return (stdout.replace(recorded, &composed), count);
    }
    // Framed: rewrite frame by frame.
    let mut out = String::new();
    let mut rest = stdout;
    while let Some(after) = rest.strip_prefix("Content-Length: ") {
        let (length, body_and_rest) = after
            .split_once("\r\n\r\n")
            .expect("framed transcript header");
        let length: usize = length.parse().expect("frame length");
        let (body, tail) = body_and_rest.split_at(length);
        let body = body.replace(recorded, &composed);
        out.push_str(&format!("Content-Length: {}\r\n\r\n{body}", body.len()));
        rest = tail;
    }
    assert!(rest.is_empty(), "unframed bytes after the last frame");
    (out, count)
}

/// The same rewrite for decoded frames: a response whose `result.tools` is the
/// recorded catalog gets the declared additions appended. Returns how many
/// frames changed.
pub fn frames_with_additions(frames: &mut [Value], allow_write: bool) -> usize {
    let recorded: Value = serde_json::from_str(recorded(allow_write)).expect("recorded catalog");
    let composed: Value =
        serde_json::from_str(&additions::tools_list(allow_write).expect("compose the catalog"))
            .expect("composed catalog");
    let mut changed = 0;
    for frame in frames {
        if frame["result"] == recorded {
            frame["result"] = composed.clone();
            changed += 1;
        }
    }
    changed
}
