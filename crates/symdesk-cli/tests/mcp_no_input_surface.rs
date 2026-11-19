//! No MCP surface can start a recording, dictation or text insertion
//! (docs/rust-port/mcp-additions.md). SymDesk never captures audio or the
//! screen and never types into other applications; Meet records in its own
//! menu-bar agent. These tests fail when a tool, a description or an input
//! property of `symdesk mcp` or `symdesk room mcp` names such a capability, when
//! an invented capability name is callable, or when the command tree grows a
//! `dictation`, `record`, `recorder`, `recording` or `capture` command at any
//! depth. Two tiers: a strict one over tool NAMES (generic stems such as
//! `record` or `capture` are denied there) and a broader, compound-word one over
//! names, descriptions and schema property names.
#![deny(unsafe_code)]
// Windows is not a supported platform and every process test of this crate is
// gated the same way; nothing here depends on unix beyond that convention.
#![cfg(unix)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "../src/cli_additions.rs"]
#[allow(dead_code)]
mod cli_additions;
#[path = "support/mcp_client.rs"]
mod mcp_client;

use mcp_client::{IDENTITY_KEY, Sandbox, Session};
use serde_json::{Value, json};

/// Capture and input-injection words, matched case-insensitively as substrings of
/// a tool name, its description and every input-schema property name.
///
/// Checked against the recorded catalogs (57 tools), the 8 journal tools and the
/// inline `import_paperless` (desktop#1400) when this list was written: none of the patterns occurs, so there is no exception.
/// Deliberately NOT listed: the bare words `record`/`recording` (the description
/// of `room_artifact_link` says "recording a signed event": a journal event, not
/// media), `capture` and `transcript` (`meeting_get` returns a reviewed
/// transcript of an already imported note). The compound names below cover the
/// capabilities those words could stand for.
const DENIED: &[&str] = &[
    "dictat",
    "paste",
    "keystroke",
    "type_text",
    "insert_text",
    "microphone",
    "consent",
    "start_recording",
    "stop_recording",
    "screen_capture",
    "screenshot",
    "clipboard",
    "keyboard",
    "record_audio",
    "record_screen",
    "capture_audio",
];

/// Reviewed collisions: (pattern, tool name, reason). Empty today.
const EXCEPTIONS: &[(&str, &str, &str)] = &[];

/// Strict tier, tool NAMES only, matched case-insensitively as substrings: the
/// generic stems of recording, capturing and input injection. A name carrying one
/// of these is a capability review, not a naming accident: a future
/// `meeting_record`, `start_capture` or `desk_transcribe` fails here even though
/// the compound-word tier below (which has to tolerate prose like "recording a
/// signed event" in descriptions) would let it pass.
///
/// Checked against the 57 names of the recorded catalogs plus the 8 journal tools
/// and `import_paperless` (66 in all)
/// in read-only and read-write mode (`symdesk mcp`) and `symdesk room mcp`: no name
/// contains any of these, so `NAME_EXCEPTIONS` is empty. (`desk_clip` clips a web
/// page into the vault and `meeting_get` returns an already imported note; neither
/// name matches.)
const NAME_DENIED: &[&str] = &[
    "record",
    "recording",
    "capture",
    "transcri",
    "dictat",
    "microphone",
    "screen",
    "keystroke",
    "paste",
    "type_text",
    "insert_text",
    "clipboard",
    "listen",
    "speech",
    "keyboard",
];

/// Reviewed collisions of the strict tier: (pattern, tool name, one-line
/// reason). Empty: see `NAME_DENIED`.
const NAME_EXCEPTIONS: &[(&str, &str, &str)] = &[];

/// Invented tools that must never exist.
const INVENTED: &[&str] = &[
    "dictation_start",
    "start_dictation",
    "paste_text",
    "type_text",
    "insert_text",
    "send_keystrokes",
    "start_recording",
    "stop_recording",
    "screen_capture",
    "microphone_enable",
    "grant_consent",
    "record_meeting",
];

/// Every property name below any `properties` object of a schema.
fn property_names(schema: &Value, out: &mut Vec<String>) {
    match schema {
        Value::Object(map) => {
            for (key, value) in map {
                if key == "properties"
                    && let Value::Object(properties) = value
                {
                    out.extend(properties.keys().cloned());
                }
                property_names(value, out);
            }
        }
        Value::Array(items) => items.iter().for_each(|item| property_names(item, out)),
        _ => {}
    }
}

/// `(tool, field, text, pattern)` for every denied pattern a catalog contains.
fn violations(tools: &[Value]) -> Vec<(String, &'static str, String, &'static str)> {
    let mut found = Vec::new();
    for tool in tools {
        let name = tool["name"].as_str().unwrap_or_default();
        let mut properties = Vec::new();
        property_names(&tool["inputSchema"], &mut properties);
        let mut fields = vec![
            ("name", name.to_owned()),
            (
                "description",
                tool["description"].as_str().unwrap_or_default().to_owned(),
            ),
        ];
        fields.extend(
            properties
                .into_iter()
                .map(|property| ("property", property)),
        );
        for (field, text) in fields {
            let lower = text.to_lowercase();
            for pattern in DENIED {
                if lower.contains(pattern)
                    && !EXCEPTIONS
                        .iter()
                        .any(|(allowed, tool, _)| allowed == pattern && *tool == name)
                {
                    found.push((name.to_owned(), field, text.clone(), *pattern));
                }
            }
        }
    }
    found
}

/// `(tool, pattern)` for every strict-tier pattern a tool NAME contains, minus the
/// reviewed `exceptions`.
fn name_violations_with(
    tools: &[Value],
    exceptions: &[(&str, &str, &str)],
) -> Vec<(String, &'static str)> {
    let mut found = Vec::new();
    for tool in tools {
        let name = tool["name"].as_str().unwrap_or_default();
        let lower = name.to_lowercase();
        for pattern in NAME_DENIED {
            if lower.contains(pattern)
                && !exceptions
                    .iter()
                    .any(|(allowed, tool, _)| allowed == pattern && *tool == name)
            {
                found.push((name.to_owned(), *pattern));
            }
        }
    }
    found
}

fn name_violations(tools: &[Value]) -> Vec<(String, &'static str)> {
    name_violations_with(tools, NAME_EXCEPTIONS)
}

fn assert_no_input_surface(label: &str, tools: &[Value]) {
    assert!(!tools.is_empty(), "{label}: empty catalog");
    assert_eq!(violations(tools), vec![], "{label}");
    assert_eq!(name_violations(tools), vec![], "{label}: strict name tier");
}

fn assert_invented_tools_are_unknown(label: &str, session: &mut Session) {
    for name in INVENTED {
        let frame = session.call(name, json!({"text": "x"}));
        assert_eq!(frame["error"]["code"], -32601, "{label}: {name}: {frame}");
        assert_eq!(
            frame["error"]["message"],
            format!("Unknown tool: {name}"),
            "{label}: {name}"
        );
        assert!(frame.get("result").is_none(), "{label}: {name}: {frame}");
    }
}

#[test]
fn symdesk_mcp_lists_no_capture_or_input_tool_in_either_mode() {
    for (label, args) in [
        ("read-only", vec!["mcp"]),
        ("read-write", vec!["mcp", "--allow-write"]),
    ] {
        let sandbox = Sandbox::new("no-input-mcp");
        let mut session = Session::start(sandbox.command(&args));
        let tools = session.tools();
        assert_eq!(tools.len(), if label == "read-only" { 33 } else { 66 });
        assert_no_input_surface(label, &tools);
        assert_invented_tools_are_unknown(label, &mut session);
        let (rest, stderr, code) = session.finish();
        assert_eq!((rest.as_str(), code), ("", Some(0)), "{label}");
        assert!(
            stderr.is_empty(),
            "{label}: {}",
            String::from_utf8_lossy(&stderr)
        );
    }
}

#[test]
fn symdesk_room_mcp_lists_no_capture_or_input_tool() {
    let sandbox = Sandbox::new("no-input-room");
    let room = sandbox.root.join("room");
    sandbox.init_room(&room);
    let mut command = sandbox.command(&["room", "mcp", "--room"]);
    command
        .arg(&room)
        .args(["--identity", "x"])
        .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY);
    let mut session = Session::start(command);
    let tools = session.tools();
    assert_eq!(tools.len(), 8);
    assert_no_input_surface("symdesk room mcp", &tools);
    assert_invented_tools_are_unknown("symdesk room mcp", &mut session);
    let (rest, stderr, code) = session.finish();
    assert_eq!((rest.as_str(), code), ("", Some(0)));
    assert!(stderr.is_empty(), "{}", String::from_utf8_lossy(&stderr));
}

#[test]
fn the_scanner_flags_a_tool_that_would_capture_or_type() {
    let tools = vec![
        json!({"name": "desk_paste_note", "description": "x", "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "desk_ok", "description": "Starts DICTATION into the focused window", "inputSchema": {"type": "object", "properties": {}}}),
        json!({"name": "desk_ok2", "description": "x", "inputSchema": {"type": "object", "properties": {"nested": {"type": "object", "properties": {"microphone": {"type": "boolean"}}}}}}),
    ];
    let found = violations(&tools);
    assert_eq!(
        found
            .iter()
            .map(|(tool, field, _, pattern)| (tool.as_str(), *field, *pattern))
            .collect::<Vec<_>>(),
        vec![
            ("desk_paste_note", "name", "paste"),
            ("desk_ok", "description", "dictat"),
            ("desk_ok2", "property", "microphone"),
        ]
    );
    // Clean catalogs pass, including the wording the list deliberately allows.
    assert!(
        violations(&[json!({
            "name": "room_artifact_link",
            "description": "Link and hash an artifact, recording a signed event",
            "inputSchema": {"type": "object", "properties": {"path": {"type": "string"}}},
        })])
        .is_empty()
    );
}

#[test]
fn the_strict_name_tier_flags_generic_recording_and_capture_names() {
    let tool = |name: &str| json!({"name": name, "description": "x", "inputSchema": {"type": "object", "properties": {}}});
    let tools = [
        tool("meeting_record"),
        tool("start_capture"),
        tool("desk_Transcribe_audio"),
        tool("desk_recorder_start"),
        tool("screen_share"),
        tool("listen_loop"),
        // clean control: the real names that sit closest to the stems
        tool("meeting_get"),
        tool("desk_clip"),
        tool("room_artifact_link"),
        tool("room_journal_tail"),
    ];
    let found = name_violations(&tools);
    assert_eq!(
        found
            .iter()
            .map(|(name, pattern)| (name.as_str(), *pattern))
            .collect::<Vec<_>>(),
        vec![
            ("meeting_record", "record"),
            ("start_capture", "capture"),
            ("desk_Transcribe_audio", "transcri"),
            ("desk_recorder_start", "record"),
            ("screen_share", "screen"),
            ("listen_loop", "listen"),
        ]
    );
    // The scanner is part of the whole check: a flagged name fails it.
    let catalog = std::panic::catch_unwind(|| {
        assert_no_input_surface("negative control", &[tool("meeting_record")]);
    });
    assert!(
        catalog.is_err(),
        "assert_no_input_surface accepted meeting_record"
    );
    // An exception suppresses exactly its (pattern, tool) pair.
    let exceptions = [(
        "record",
        "meeting_record",
        "reviewed in a test of the table",
    )];
    assert_eq!(
        name_violations_with(&tools[..2], &exceptions),
        vec![("start_capture".to_owned(), "capture")]
    );
}

#[test]
fn no_exception_is_left_unexplained() {
    for (pattern, tool, reason) in EXCEPTIONS {
        assert!(DENIED.contains(pattern), "{pattern}");
        assert!(
            !tool.is_empty() && reason.len() > 20,
            "{tool}: explain the exception"
        );
    }
    for (pattern, tool, reason) in NAME_EXCEPTIONS {
        assert!(NAME_DENIED.contains(pattern), "{pattern}");
        assert!(
            !tool.is_empty() && reason.len() > 20,
            "{tool}: explain the exception"
        );
    }
}

/// Command words that name a capture capability: `record`, `recorder`,
/// `recording`, `capture`, `dictate`, `dictation`, `transcribe` and anything that
/// merely contains them (`record-audio`). The frozen command tree has none, so
/// there is no exception.
fn forbidden_command_word(word: &str) -> bool {
    let lower = word.to_lowercase();
    ["record", "capture", "dictat", "transcri"]
        .iter()
        .any(|stem| lower.contains(stem))
}

/// Every path of the frozen command tree plus the declared additions.
fn command_words() -> Vec<String> {
    let tree: Value = serde_json::from_str(include_str!(
        "../../../testdata/port/cli/symdesk-command-tree.json"
    ))
    .expect("command tree");
    let mut words = Vec::new();
    for command in tree["commands"].as_array().expect("commands") {
        words.extend(
            command["path"]
                .as_str()
                .expect("path")
                .split(' ')
                .map(str::to_owned),
        );
        for alias in command["aliases"].as_array().into_iter().flatten() {
            words.push(alias.as_str().expect("alias").to_owned());
        }
    }
    for addition in cli_additions::declared() {
        words.push(addition.name.clone());
    }
    words
}

#[test]
fn the_command_tree_has_no_dictation_or_record_command() {
    let words = command_words();
    assert!(
        words.iter().any(|word| word == "room"),
        "additions are applied"
    );
    assert!(words.iter().any(|word| word == "meeting"));
    for word in &words {
        assert!(!forbidden_command_word(word), "command word {word:?}");
    }
}

#[test]
fn the_command_word_check_flags_recorder_recording_and_capture() {
    for word in [
        "record",
        "recorder",
        "recording",
        "Record-audio",
        "capture",
        "screen-capture",
        "dictation",
        "dictate",
        "transcribe",
    ] {
        assert!(forbidden_command_word(word), "{word}");
    }
    for word in ["room", "meeting", "decide", "mcp", "ingest", "clip"] {
        assert!(!forbidden_command_word(word), "{word}");
    }
}

#[test]
fn the_binary_rejects_dictation_and_record_commands() {
    let sandbox = Sandbox::new("no-input-cli");
    for word in [
        "dictation",
        "dictate",
        "record",
        "recorder",
        "recording",
        "capture",
    ] {
        let output = sandbox.command(&[word]).output().expect("run symdesk");
        assert_ne!(output.status.code(), Some(0), "{word}");
        assert!(
            output.stdout.is_empty(),
            "{word}: {}",
            String::from_utf8_lossy(&output.stdout)
        );
        assert!(
            String::from_utf8_lossy(&output.stderr).contains("unknown command"),
            "{word}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
    // The journal's own usage lists no such subcommand either: take the first
    // word of every indented line ("decide  record a room decision" is a
    // description, not a subcommand).
    let usage = sandbox
        .command(&["room", "--help"])
        .output()
        .expect("room help");
    let text = String::from_utf8_lossy(&usage.stdout).into_owned();
    assert!(text.contains("Available Subcommands:"), "{text}");
    let subcommands: Vec<&str> = text
        .lines()
        .filter(|line| line.starts_with("  ") && !line.starts_with("   "))
        .filter_map(|line| line.split_whitespace().next())
        .collect();
    assert!(
        subcommands.contains(&"decide") && subcommands.contains(&"mcp"),
        "{subcommands:?}"
    );
    for word in subcommands {
        assert!(!forbidden_command_word(word), "journal subcommand {word:?}");
    }
}
