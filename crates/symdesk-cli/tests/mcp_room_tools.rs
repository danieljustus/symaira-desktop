//! The journal tools served by `symdesk mcp` (docs/rust-port/mcp-additions.md):
//! result bytes equal `symdesk room mcp` for the same call, reads change nothing,
//! writes append signed events, no mode or identity gap, stdout stays clean.
#![deny(unsafe_code)]
// Windows is not a supported platform and every process test of this crate is
// gated the same way; nothing here depends on unix beyond that convention.
#![cfg(unix)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "support/mcp_client.rs"]
mod mcp_client;

use std::{fs, path::Path};

use mcp_client::{IDENTITY_KEY, Sandbox, Session, copy_tree, snapshot, tool_text};
use serde_json::{Value, json};

const READ_TOOLS: [&str; 4] = [
    "room_status",
    "room_journal_tail",
    "room_artifact_list",
    "room_run_wait",
];
const WRITE_TOOLS: [&str; 4] = [
    "room_note_post",
    "room_artifact_link",
    "room_run_request",
    "room_checkpoint_request",
];

/// A room with one signed run request, an artifact file and nothing else.
struct Fixture {
    sandbox: Sandbox,
}

impl Fixture {
    fn new(label: &str) -> Self {
        Self {
            sandbox: Sandbox::new(label),
        }
    }

    fn room(&self, name: &str) -> std::path::PathBuf {
        self.sandbox.root.join(name)
    }

    /// `symdesk mcp` over room `room`, as `symdesk` itself would be registered.
    fn symdesk_mcp(&self, room: &Path, allow_write: bool, identity: bool) -> Session {
        let mut args = vec!["mcp"];
        if allow_write {
            args.push("--allow-write");
        }
        let mut command = self.sandbox.command(&args);
        command.env("SYMROOM_ROOM_DIR", room);
        if identity {
            command
                .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY)
                .env("SYMROOM_DEFAULT_IDENTITY", "x");
        }
        Session::start(command)
    }

    /// The reference server: `symdesk room mcp`.
    fn room_mcp(&self, room: &Path) -> Session {
        let mut command = self.sandbox.command(&["room", "mcp", "--room"]);
        command
            .arg(room)
            .args(["--identity", "x"])
            .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY);
        Session::start(command)
    }

    /// Two identical rooms (same journal bytes) with an artifact file in each.
    fn twin_rooms(&self) -> (std::path::PathBuf, std::path::PathBuf) {
        let origin = self.room("origin");
        self.sandbox.init_room(&origin);
        fs::write(origin.join("notes.txt"), "journal artifact\n").expect("artifact");
        let (a, b) = (self.room("room-a"), self.room("room-b"));
        copy_tree(&origin, &a);
        copy_tree(&origin, &b);
        (a, b)
    }
}

/// Parsed text of a result with the fields that are random or clock-dependent
/// blanked: the event id, timestamp, signature, the hash link to the previous
/// (random) event, and a checkpoint id.
fn masked(frame: &Value) -> Value {
    fn blank(value: &mut Value) {
        match value {
            Value::Object(map) => {
                for key in ["id", "ts", "sig", "prev", "checkpoint_id"] {
                    if map.contains_key(key) {
                        map.insert(key.to_owned(), json!("<masked>"));
                    }
                }
                map.values_mut().for_each(blank);
            }
            Value::Array(items) => items.iter_mut().for_each(blank),
            _ => {}
        }
    }
    let (text, is_error) = tool_text(frame);
    let mut event: Value = serde_json::from_str(&text).unwrap_or(Value::String(text));
    blank(&mut event);
    json!({"is_error": is_error, "event": event})
}

#[test]
fn read_and_write_results_equal_symdesk_room_mcp() {
    let fixture = Fixture::new("room-equivalence");
    let (room_a, room_b) = fixture.twin_rooms();
    let artifact_a = room_a.join("notes.txt");
    let artifact_b = room_b.join("notes.txt");

    let mut reference = fixture.room_mcp(&room_a);
    let mut embedded = fixture.symdesk_mcp(&room_b, true, true);

    // Byte-exact: reads, and writes whose event id and signature are deterministic
    // (artifact link, run request). `room_run_wait` times out the same way.
    let exact = [
        ("room_status", json!({})),
        ("room_journal_tail", json!({"limit": 5})),
        ("room_journal_tail", json!({"limit": "five"})),
        ("room_artifact_list", json!({})),
        (
            "room_run_request",
            json!({"title": "Equivalence run", "adapter": "none"}),
        ),
        ("room_run_request", json!({"title": ""})),
        ("room_run_wait", json!({})),
        (
            "room_run_wait",
            json!({"run_id": "run_missing", "timeout_seconds": 0.3}),
        ),
        ("room_artifact_list", json!({})),
        ("room_journal_tail", json!({"limit": 50})),
    ];
    for (name, arguments) in exact {
        let want = reference.call_raw(name, arguments.clone());
        let got = embedded.call_raw(name, arguments.clone());
        assert_eq!(got, want, "{name} {arguments}");
    }
    // The artifact link differs only in the absolute path argument.
    let want = reference.call_raw(
        "room_artifact_link",
        json!({"path": artifact_a, "title": "Notes"}),
    );
    let got = embedded.call_raw(
        "room_artifact_link",
        json!({"path": artifact_b, "title": "Notes"}),
    );
    assert_eq!(got, want, "room_artifact_link");
    assert!(!tool_text(&serde_json::from_str(&got).unwrap()).1);
    for (name, arguments) in [
        ("room_artifact_list", json!({})),
        ("room_status", json!({})),
    ] {
        assert_eq!(
            embedded.call_raw(name, arguments.clone()),
            reference.call_raw(name, arguments),
            "{name} after the link"
        );
    }
    // A path outside the artifact root is refused the same way.
    let outside = fixture.sandbox.root.join("outside.txt");
    fs::write(&outside, "x").expect("outside");
    let want = reference.call_raw("room_artifact_link", json!({"path": outside}));
    assert_eq!(
        embedded.call_raw("room_artifact_link", json!({"path": outside})),
        want
    );

    // Random ids and clock timestamps: same shape, same content otherwise.
    for (name, arguments) in [
        ("room_note_post", json!({"text": "hello <journal> & co"})),
        ("room_note_post", json!({})),
        (
            "room_checkpoint_request",
            json!({"run_id": "run_x", "question": "ship it?"}),
        ),
        ("room_checkpoint_request", json!({"run_id": "run_x"})),
    ] {
        let want: Value =
            serde_json::from_str(&reference.call_raw(name, arguments.clone())).unwrap();
        let got: Value = serde_json::from_str(&embedded.call_raw(name, arguments.clone())).unwrap();
        assert_eq!(masked(&got), masked(&want), "{name} {arguments}");
    }
    // The text is Go-escaped inside the journal event, like `symdesk room mcp`.
    let posted = embedded.call_raw("room_note_post", json!({"text": "a<b>&c"}));
    reference.call_raw("room_note_post", json!({"text": "a<b>&c"}));
    assert!(
        posted.contains("a\\\\u003cb\\\\u003e\\\\u0026c"),
        "{posted}"
    );
    // Unknown names are the same JSON-RPC error.
    let want = reference.call_raw("room_nope", json!({}));
    assert_eq!(embedded.call_raw("room_nope", json!({})), want);
    assert!(want.contains("-32601") && want.contains("Unknown tool: room_nope"));

    // What `symdesk mcp` appended verifies: chain and signatures.
    let verify = fixture
        .sandbox
        .command(&["room", "verify"])
        .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY)
        .env("SYMROOM_ROOM_DIR", &room_b)
        .current_dir(&room_b)
        .output()
        .expect("room verify");
    assert!(
        verify.status.success(),
        "{}{}",
        String::from_utf8_lossy(&verify.stdout),
        String::from_utf8_lossy(&verify.stderr)
    );

    for session in [reference, embedded] {
        let (rest, stderr, code) = session.finish();
        assert_eq!(rest, "", "nothing but frames on stdout");
        assert_eq!(code, Some(0), "{}", String::from_utf8_lossy(&stderr));
    }
}

#[test]
fn read_tools_change_nothing_and_write_tools_append() {
    let fixture = Fixture::new("room-modes");
    let room = fixture.room("room");
    fixture.sandbox.init_room(&room);
    fs::write(room.join("notes.txt"), "journal artifact\n").expect("artifact");
    let before = snapshot(&room);

    // Read-only mode: all four reads work, none of them touches a file.
    let mut read_only = fixture.symdesk_mcp(&room, false, true);
    let listed: Vec<String> = read_only
        .tools()
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .filter(|name| name.starts_with("room_"))
        .map(str::to_owned)
        .collect();
    assert_eq!(
        listed.iter().map(String::as_str).collect::<Vec<_>>(),
        READ_TOOLS
    );
    let arguments = |name: &str| match name {
        "room_run_wait" => json!({"run_id": "run_none", "timeout_seconds": 0.2}),
        "room_journal_tail" => json!({"limit": 3}),
        _ => json!({}),
    };
    for name in READ_TOOLS {
        let frame = read_only.call(name, arguments(name));
        assert!(frame["result"].is_object(), "{name}: {frame}");
        assert_eq!(snapshot(&room), before, "{name} wrote into the room");
    }
    // Write tools are not served in read-only mode: the recorded refusal.
    for name in WRITE_TOOLS {
        let frame = read_only.call(
            name,
            json!({"text": "x", "path": "notes.txt", "title": "t", "run_id": "r", "question": "q"}),
        );
        assert_eq!(frame["error"]["code"], -32601, "{name}: {frame}");
        assert_eq!(frame["error"]["message"], format!("Unknown tool: {name}"));
        assert_eq!(snapshot(&room), before, "{name} wrote into the room");
    }
    let (rest, stderr, code) = read_only.finish();
    assert_eq!(
        (rest.as_str(), code),
        ("", Some(0)),
        "{}",
        String::from_utf8_lossy(&stderr)
    );

    // Read-write mode: every write tool appends exactly to the journal.
    let mut read_write = fixture.symdesk_mcp(&room, true, true);
    let listed: Vec<String> = read_write
        .tools()
        .iter()
        .filter_map(|tool| tool["name"].as_str())
        .filter(|name| name.starts_with("room_"))
        .map(str::to_owned)
        .collect();
    assert_eq!(listed.len(), 8);
    let write_calls = [
        ("room_note_post", json!({"text": "first"})),
        (
            "room_artifact_link",
            json!({"path": room.join("notes.txt")}),
        ),
        ("room_run_request", json!({"title": "Run one"})),
        (
            "room_checkpoint_request",
            json!({"run_id": "run_one", "question": "ok?"}),
        ),
    ];
    for (name, arguments) in write_calls {
        let state = snapshot(&room);
        let frame = read_write.call(name, arguments);
        let (text, is_error) = tool_text(&frame);
        assert!(!is_error, "{name}: {text}");
        let event: Value = serde_json::from_str(&text).expect("event text");
        assert!(
            event["sig"].as_str().is_some_and(|sig| !sig.is_empty()),
            "{name}: signed"
        );
        assert_ne!(snapshot(&room), state, "{name} appended nothing");
    }
    // A run is requested, never approved by these tools: waiting for it times out.
    let requested = read_write.call("room_run_request", json!({"title": "Pending"}));
    let run: Value = serde_json::from_str(&tool_text(&requested).0).expect("event");
    let run_id = format!(
        "run_{}",
        run["id"].as_str().expect("id").trim_start_matches("ev_")
    );
    let wait = read_write.call(
        "room_run_wait",
        json!({"run_id": run_id, "timeout_seconds": 0.3}),
    );
    assert_eq!(
        tool_text(&wait),
        ("wait timed out before approval decision".to_owned(), true)
    );
    let (rest, stderr, code) = read_write.finish();
    assert_eq!(
        (rest.as_str(), code),
        ("", Some(0)),
        "{}",
        String::from_utf8_lossy(&stderr)
    );
}

#[test]
fn a_missing_identity_fails_the_write_call_and_not_the_server() {
    let fixture = Fixture::new("room-no-identity");
    let room = fixture.room("room");
    fixture.sandbox.init_room(&room);
    let before = snapshot(&room);

    let mut server = fixture.symdesk_mcp(&room, true, false);
    let (text, is_error) = tool_text(&server.call("room_note_post", json!({"text": "unsigned"})));
    assert!(is_error, "{text}");
    assert!(text.contains("identity"), "{text}");
    assert_eq!(
        snapshot(&room),
        before,
        "nothing is written without a signer"
    );
    // The rest of the server is unaffected.
    assert!(!tool_text(&server.call("room_status", json!({}))).1);
    assert_eq!(
        serde_json::from_str::<Value>(&tool_text(&server.call("desk_status", json!({}))).0)
            .unwrap()["capabilities"],
        "read_write"
    );
    let (rest, _, code) = server.finish();
    assert_eq!((rest.as_str(), code), ("", Some(0)));
}

#[test]
fn a_directory_without_a_room_is_a_tool_error() {
    let fixture = Fixture::new("room-absent");
    let empty = fixture.room("not-a-room");
    fs::create_dir_all(&empty).expect("dir");
    let mut server = fixture.symdesk_mcp(&empty, true, true);
    for name in ["room_status", "room_journal_tail", "room_artifact_list"] {
        let frame = server.call(name, json!({}));
        assert!(frame["result"].is_object(), "{name}: {frame}");
    }
    let (_, is_error) = tool_text(&server.call("room_status", json!({})));
    assert!(is_error);
    let (rest, _, code) = server.finish();
    assert_eq!((rest.as_str(), code), ("", Some(0)));
}

/// Every file and directory below `dir` (directories as `None`): an empty
/// `journal/` directory counts as a change.
fn listing(dir: &Path) -> std::collections::BTreeMap<String, Option<Vec<u8>>> {
    fn walk(
        base: &Path,
        dir: &Path,
        out: &mut std::collections::BTreeMap<String, Option<Vec<u8>>>,
    ) {
        for entry in fs::read_dir(dir).expect("read dir") {
            let path = entry.expect("entry").path();
            let name = path
                .strip_prefix(base)
                .expect("below base")
                .to_string_lossy()
                .into_owned();
            if path.is_dir() {
                out.insert(name, None);
                walk(base, &path, out);
            } else {
                out.insert(name, Some(fs::read(&path).expect("read file")));
            }
        }
    }
    let mut out = std::collections::BTreeMap::new();
    walk(dir, dir, &mut out);
    out
}

/// A directory that is no room: empty, or full of files (a vault, `$HOME`)
/// with a file the artifact tool could link.
fn non_rooms(fixture: &Fixture) -> Vec<(&'static str, std::path::PathBuf)> {
    let empty = fixture.room("empty");
    fs::create_dir_all(&empty).expect("empty dir");
    let busy = fixture.room("busy");
    fs::create_dir_all(busy.join("sub")).expect("busy dir");
    fs::write(busy.join("notes.txt"), "not a journal artifact\n").expect("file");
    fs::write(busy.join("sub").join("deep.md"), "# deep\n").expect("file");
    vec![("empty", empty), ("with files", busy)]
}

fn write_arguments(name: &str, dir: &Path) -> Value {
    match name {
        "room_note_post" => json!({"text": "must not land anywhere"}),
        "room_artifact_link" => json!({"path": dir.join("notes.txt"), "title": "t"}),
        "room_run_request" => json!({"title": "must not land anywhere"}),
        _ => json!({"run_id": "run_x", "question": "q"}),
    }
}

#[test]
fn write_tools_change_nothing_in_a_directory_that_is_not_a_room() {
    let fixture = Fixture::new("room-keep-out");
    for (label, dir) in non_rooms(&fixture) {
        let before = listing(&dir);
        // The room directory is named explicitly ...
        let mut named = fixture.symdesk_mcp(&dir, true, true);
        // ... or left to the default, the server's working directory.
        let mut command = fixture.sandbox.command(&["mcp", "--allow-write"]);
        command
            .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY)
            .env("SYMROOM_DEFAULT_IDENTITY", "x")
            .current_dir(&dir);
        let mut by_cwd = Session::start(command);
        for (how, session) in [("SYMROOM_ROOM_DIR", &mut named), ("cwd", &mut by_cwd)] {
            for name in WRITE_TOOLS {
                let frame = session.call(name, write_arguments(name, &dir));
                let (text, is_error) = tool_text(&frame);
                assert!(is_error, "{label} via {how}: {name}: {text}");
                assert!(
                    text.contains("not a room") && text.contains("SYMROOM_ROOM_DIR"),
                    "{label} via {how}: {name}: {text}"
                );
                assert_eq!(listing(&dir), before, "{label} via {how}: {name} wrote");
            }
        }
        for session in [named, by_cwd] {
            let (rest, stderr, code) = session.finish();
            assert_eq!(
                (rest.as_str(), code),
                ("", Some(0)),
                "{}",
                String::from_utf8_lossy(&stderr)
            );
        }
    }
}

#[test]
fn symdesk_room_mcp_keeps_note_run_and_checkpoint_out_of_a_directory_that_is_not_a_room() {
    // `symdesk room mcp` keeps the recorded Go behaviour byte for byte
    // (testdata/port/room/mcp-mutations.json, `mutation_no_room`), which still
    // lets `room_artifact_link` sign into a directory without `room.toml`; the
    // room is an explicit `--room` flag there. The other three tools refuse.
    let fixture = Fixture::new("room-keep-out-reference");
    for (label, dir) in non_rooms(&fixture) {
        let before = listing(&dir);
        let mut server = fixture.room_mcp(&dir);
        for name in [
            "room_note_post",
            "room_run_request",
            "room_checkpoint_request",
        ] {
            let (text, is_error) = tool_text(&server.call(name, write_arguments(name, &dir)));
            assert!(is_error, "{label}: {name}: {text}");
            assert!(text.contains("room.toml"), "{label}: {name}: {text}");
            assert_eq!(listing(&dir), before, "{label}: {name} wrote");
        }
        let (rest, _, code) = server.finish();
        assert_eq!((rest.as_str(), code), ("", Some(0)));
    }
}

#[test]
fn framed_transport_answers_with_a_matching_content_length() {
    use std::io::Write;
    let fixture = Fixture::new("room-framed");
    let room = fixture.room("room");
    fixture.sandbox.init_room(&room);
    let body = r#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"room_status","arguments":{}}}"#;
    let mut command = fixture.sandbox.command(&["mcp"]);
    command
        .env("SYMROOM_ROOM_DIR", &room)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    let mut child = command.spawn().expect("start");
    write!(
        child.stdin.take().expect("stdin"),
        "Content-Length: {}\r\n\r\n{body}",
        body.len()
    )
    .expect("write");
    let output = child.wait_with_output().expect("output");
    assert!(output.status.success());
    let stdout = String::from_utf8(output.stdout).expect("utf-8");
    let (header, reply) = stdout.split_once("\r\n\r\n").expect("framed reply");
    assert_eq!(header, format!("Content-Length: {}", reply.len()));
    let frame: Value = serde_json::from_str(reply).expect("frame");
    assert_eq!(frame["id"], 7);
    assert!(!tool_text(&frame).1, "{frame}");
    assert!(
        output.stderr.is_empty(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}
