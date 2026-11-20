//! Post-oracle MCP additions (docs/rust-port/mcp-additions.md): the catalog
//! `symdesk mcp` serves is the Go recording plus exactly the declared additions.
//! The recording is never edited; these tests keep both sides honest.
#![deny(unsafe_code)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "support/mcp_additions.rs"]
mod mcp_additions;
#[path = "support/mcp_client.rs"]
mod mcp_client;

use mcp_additions::additions::{self, Addition, Definition, Mode};
use mcp_client::{Sandbox, Session};
use serde_json::{Value, json};

const RECORDED_READ_ONLY: &str = include_str!("../src/mcp/assets/tools-read-only.json");
const RECORDED_READ_WRITE: &str = include_str!("../src/mcp/assets/tools-read-write.json");
const INVENTORY: &str = include_str!("../../../testdata/port/mcp/symdesk-tools.json");

/// Every addition the product declares: the reviewer's view of the new surface.
const DECLARED: &[(&str, Mode)] = &[
    ("room_status", Mode::ReadOnly),
    ("room_journal_tail", Mode::ReadOnly),
    ("room_note_post", Mode::Write),
    ("room_artifact_list", Mode::ReadOnly),
    ("room_artifact_link", Mode::Write),
    ("room_run_request", Mode::Write),
    ("room_run_wait", Mode::ReadOnly),
    ("room_checkpoint_request", Mode::Write),
    // desktop#1400: the one tool of the retired `symingest mcp` that was missing.
    ("import_paperless", Mode::Write),
];

/// The journal's tools: `DECLARED` before the inline ones.
const JOURNAL_TOOLS: usize = 8;

fn names(catalog: &str) -> Vec<String> {
    let value: Value = serde_json::from_str(catalog).expect("catalog");
    value["tools"]
        .as_array()
        .expect("tools")
        .iter()
        .map(|tool| tool["name"].as_str().expect("name").to_owned())
        .collect()
}

fn add(name: &str, mode: Mode) -> Addition {
    Addition {
        name: name.to_owned(),
        mode,
        definition: Definition::Symroom,
    }
}

fn inline(name: &str, mode: Mode, description: &str, schema: Value) -> Addition {
    Addition {
        name: name.to_owned(),
        mode,
        definition: Definition::Inline {
            description: description.to_owned(),
            input_schema: schema,
        },
    }
}

#[test]
fn the_declared_additions_are_exactly_the_reviewed_list() {
    let actual: Vec<(&str, Mode)> = additions::declared()
        .iter()
        .map(|addition| (addition.name.as_str(), addition.mode))
        .collect();
    assert_eq!(actual, DECLARED);
}

#[test]
fn the_table_and_the_journal_library_agree() {
    let library = symroom_cli::mcp_tool_definitions();
    // Same tools in the same order as `symdesk room mcp` lists them, then the
    // inline ones.
    assert_eq!(
        library
            .iter()
            .map(|tool| tool.name.as_str())
            .collect::<Vec<_>>(),
        DECLARED[..JOURNAL_TOOLS]
            .iter()
            .map(|(name, _)| *name)
            .collect::<Vec<_>>()
    );
    for (tool, (name, mode)) in library.iter().zip(DECLARED) {
        assert_eq!(&tool.name, name);
        let expected = if tool.mutates {
            Mode::Write
        } else {
            Mode::ReadOnly
        };
        assert_eq!(expected, *mode, "{name}: mode");
        assert!(!tool.description.is_empty(), "{name}: description");
        assert_eq!(tool.input_schema["type"], "object", "{name}: schema");
    }
}

#[test]
fn no_declared_tool_shadows_a_recorded_one() {
    let mut recorded = names(RECORDED_READ_ONLY);
    recorded.extend(names(RECORDED_READ_WRITE));
    let inventory: Value = serde_json::from_str(INVENTORY).expect("inventory");
    recorded.extend(
        inventory["tools"]
            .as_array()
            .expect("tools")
            .iter()
            .map(|tool| tool["name"].as_str().expect("name").to_owned()),
    );
    for (name, _) in DECLARED {
        assert!(
            !recorded.iter().any(|recorded| recorded == name),
            "{name} shadows a recorded tool"
        );
    }
    assert_eq!(names(RECORDED_READ_ONLY).len(), 29);
    assert_eq!(names(RECORDED_READ_WRITE).len(), 57);
    additions::check(additions::declared(), &recorded).expect("the table is consistent");
}

#[test]
fn a_bad_table_is_rejected() {
    let recorded = additions::recorded_names();
    let check = |entries: Vec<Addition>| additions::check(&entries, &recorded);
    assert!(
        check(vec![add("desk_status", Mode::ReadOnly)])
            .unwrap_err()
            .contains("shadows")
    );
    assert!(
        check(vec![add("split_pdf", Mode::Write)])
            .unwrap_err()
            .contains("shadows")
    );
    assert!(
        check(vec![
            add("room_status", Mode::ReadOnly),
            add("room_status", Mode::ReadOnly)
        ])
        .unwrap_err()
        .contains("twice")
    );
    assert!(
        check(vec![add("room_nope", Mode::ReadOnly)])
            .unwrap_err()
            .contains("no such tool")
    );
    assert!(
        check(vec![add("room_status", Mode::Write)])
            .unwrap_err()
            .contains("journal says")
    );
    assert!(
        check(vec![add("room_note_post", Mode::ReadOnly)])
            .unwrap_err()
            .contains("journal says")
    );
    // Inline definitions (desktop#1400): a reviewed description and an object
    // schema, write mode only, and never a name the journal also serves.
    let object = json!({"type": "object"});
    check(vec![inline(
        "a_tool",
        Mode::Write,
        "does a thing",
        object.clone(),
    )])
    .expect("a well-formed inline tool");
    assert!(
        check(vec![inline(
            "a_tool",
            Mode::ReadOnly,
            "does a thing",
            object.clone()
        )])
        .unwrap_err()
        .contains("must be declared write")
    );
    assert!(
        check(vec![inline("a_tool", Mode::Write, "  ", object.clone())])
            .unwrap_err()
            .contains("empty description")
    );
    assert!(
        check(vec![inline(
            "a_tool",
            Mode::Write,
            "x",
            json!({"type": "string"})
        )])
        .unwrap_err()
        .contains("object schema")
    );
    assert!(
        check(vec![inline(
            "room_status",
            Mode::Write,
            "x",
            object.clone()
        )])
        .unwrap_err()
        .contains("the journal serves")
    );
    assert!(
        check(vec![inline(
            "desk_status",
            Mode::Write,
            "x",
            object.clone()
        )])
        .unwrap_err()
        .contains("shadows")
    );
    assert!(
        check(vec![inline(
            "import_paperless_approve",
            Mode::Write,
            "x",
            object
        )])
        .unwrap_err()
        .contains("approvals")
    );
    for name in ["room_run_approve", "room_grant_access", "room_decide"] {
        assert!(
            check(vec![add(name, Mode::Write)])
                .unwrap_err()
                .contains("approvals"),
            "{name}"
        );
    }
    assert!(
        check(vec![add("Room Status", Mode::ReadOnly)])
            .unwrap_err()
            .contains("invalid")
    );
    for table in [
        r#"{"schema_version":2,"additions":[]}"#,
        r#"{"schema_version":1,"additions":[],"extra":1}"#,
        r#"{"schema_version":1,"additions":[{"name":"a","mode":"rw","definition":{"source":"symroom"}}]}"#,
        r#"{"schema_version":1,"additions":[{"name":"a","mode":"write","definition":{"source":"elsewhere"}}]}"#,
        r#"{"schema_version":1,"additions":[{"name":"a","mode":"write","definition":{"source":"symroom"},"x":1}]}"#,
        r#"{"schema_version":1,"additions":[{"name":"a","mode":"write","definition":{"source":"inline","description":"d"}}]}"#,
        r#"{"schema_version":1,"additions":[{"name":"a","mode":"write","definition":{"source":"inline","description":"d","input_schema":{},"x":1}}]}"#,
    ] {
        assert!(additions::parse(table).is_err(), "{table}");
    }
}

#[test]
fn an_addition_named_like_a_recorded_alias_is_rejected() {
    // Independent of the catalogs: the alias list alone is enough.
    let aliases = additions::with_aliases(Vec::new());
    assert_eq!(aliases, additions::RECORDED_ALIASES);
    assert!(aliases.iter().any(|alias| alias == "search_documents"));
    for alias in additions::RECORDED_ALIASES {
        for recorded in [&aliases, &Vec::new(), &additions::recorded_names()] {
            let error = additions::check(&[add(alias, Mode::Write)], recorded).unwrap_err();
            assert!(error.contains("shadows"), "{alias}: {error}");
        }
    }
    // The shipped table uses none of them.
    additions::check(additions::declared(), &aliases).expect("no alias is shadowed");
}

#[test]
fn compose_keeps_every_recorded_byte_and_appends_the_declared_tools() {
    for (allow_write, recorded) in [(false, RECORDED_READ_ONLY), (true, RECORDED_READ_WRITE)] {
        let recorded = recorded.trim_end();
        let composed = additions::tools_list(allow_write).expect("compose");
        // Byte identity of the recorded part: everything before the closing `]}`.
        let head = recorded
            .strip_suffix("]}")
            .expect("recorded catalog ends with ]}");
        assert!(composed.starts_with(head), "recorded bytes changed");
        assert!(composed.ends_with("]}"));
        let tail = &composed[head.len()..];
        assert!(tail.starts_with(",{\"annotations\":"), "{tail}");
        assert!(composed.len() > recorded.len());

        let list: Value = serde_json::from_str(&composed).expect("composed catalog");
        let recorded_list: Value = serde_json::from_str(recorded).expect("recorded catalog");
        let tools = list["tools"].as_array().expect("tools");
        let recorded_tools = recorded_list["tools"].as_array().expect("tools");
        assert_eq!(&tools[..recorded_tools.len()], recorded_tools.as_slice());
        let wanted: Vec<&(&str, Mode)> = DECLARED
            .iter()
            .filter(|(_, mode)| allow_write || *mode == Mode::ReadOnly)
            .collect();
        assert_eq!(tools.len(), recorded_tools.len() + wanted.len());
        let library = symroom_cli::mcp_tool_definitions();
        for (tool, (name, mode)) in tools[recorded_tools.len()..].iter().zip(wanted) {
            let Some(definition) = library.iter().find(|tool| tool.name == *name) else {
                // An inline tool: its definition is the table's own; the literal
                // pin below is the review of its bytes.
                assert_eq!(tool["name"], *name);
                assert_eq!(tool["annotations"], json!({}), "{name}: inline tools write");
                continue;
            };
            // The recorded convention: reads carry readOnlyHint, writes `{}`.
            let annotations = match mode {
                Mode::ReadOnly => json!({"readOnlyHint": true}),
                Mode::Write => json!({}),
            };
            assert_eq!(
                tool,
                &json!({
                    "annotations": annotations,
                    "description": definition.description,
                    "inputSchema": definition.input_schema,
                    "name": name,
                }),
                "{name}"
            );
        }
    }
}

/// Independent byte pins for every added tool: key order, annotations and the
/// journal's definitions as reviewed today (written out literally, and equal to
/// `testdata/port/mcp/symroom-tools.json` when they were pinned). A change of the
/// journal's own tool text fails here on purpose.
const ROOM_STATUS: &str = r#"{"annotations":{"readOnlyHint":true},"description":"Return room metadata and journal statistics","inputSchema":{"properties":{},"type":"object"},"name":"room_status"}"#;
const ROOM_JOURNAL_TAIL: &str = r#"{"annotations":{"readOnlyHint":true},"description":"Return the merged signed journal tail","inputSchema":{"properties":{"limit":{"type":"integer"}},"type":"object"},"name":"room_journal_tail"}"#;
const ROOM_NOTE_POST: &str = r#"{"annotations":{},"description":"Post a signed note to the room journal","inputSchema":{"properties":{"text":{"type":"string"}},"required":["text"],"type":"object"},"name":"room_note_post"}"#;
const ROOM_ARTIFACT_LIST: &str = r#"{"annotations":{"readOnlyHint":true},"description":"List linked room artifacts","inputSchema":{"properties":{},"type":"object"},"name":"room_artifact_list"}"#;
const ROOM_ARTIFACT_LINK: &str = r#"{"annotations":{},"description":"Link and hash an artifact, recording a signed event","inputSchema":{"properties":{"path":{"type":"string"},"title":{"type":"string"}},"required":["path"],"type":"object"},"name":"room_artifact_link"}"#;
const ROOM_RUN_REQUEST: &str = r#"{"annotations":{},"description":"Request a run with a signed journal event","inputSchema":{"properties":{"adapter":{"type":"string"},"plan_file":{"type":"string"},"title":{"type":"string"}},"required":["title"],"type":"object"},"name":"room_run_request"}"#;
const ROOM_RUN_WAIT: &str = r#"{"annotations":{"readOnlyHint":true},"description":"Wait for a run approval decision","inputSchema":{"properties":{"run_id":{"type":"string"},"timeout_seconds":{"type":"number"}},"required":["run_id"],"type":"object"},"name":"room_run_wait"}"#;
const ROOM_CHECKPOINT_REQUEST: &str = r#"{"annotations":{},"description":"Request a signed human checkpoint","inputSchema":{"properties":{"question":{"type":"string"},"run_id":{"type":"string"}},"required":["run_id","question"],"type":"object"},"name":"room_checkpoint_request"}"#;

/// `import_paperless` (desktop#1400): the definition is inline in
/// `tools-additions.json`; written out literally here so a change of the reviewed
/// text fails this test. Legacy `symingest` arguments `base_url`, `token`,
/// `vault_path`, `archive_path`, `db_path` and `report_path` are deliberately not
/// part of the schema (docs/mcp-ingest-migration.md).
const IMPORT_PAPERLESS: &str = r#"{"annotations":{},"description":"Import documents from a Paperless-ngx instance into the vault: downloads the original files and ingests them with the Paperless metadata (tags, correspondent, document type). Resumable: documents that are already imported are skipped. The instance URL (SYMINGEST_PAPERLESS_BASE_URL or PAPERLESS_URL), the API token (a secret reference: SYMDESK_PAPERLESS_TOKEN_REF, default env://PAPERLESS_TOKEN) and the vault, archive and document store come from the server configuration, never from the call. A call is checked between the pages of a listing and between documents: when deadline_seconds is reached, or the server is cancelled, it stops at the next check and reports what was imported with interrupted and reason. A document already under way is finished first: its download is bounded at 600 seconds and its OCR at the time left to the deadline, between 60 and 600 seconds.","inputSchema":{"properties":{"deadline_seconds":{"description":"Time budget of the call in seconds (default 3600, at most 21600): the call stops at its next check after it (see the description). A rerun imports the rest","type":"integer"},"dry_run":{"description":"List what would be imported without writing","type":"boolean"},"ids":{"description":"Import only these Paperless document IDs (array, or a comma-separated string); takes precedence over since and limit","oneOf":[{"items":{"type":"integer"},"type":"array"},{"type":"string"}]},"limit":{"description":"Import at most N documents (newest first); 0 means no limit","type":"integer"},"preserve_storage_paths":{"description":"Place notes under vault subdirectories derived from each document's Paperless storage path","type":"boolean"},"since":{"description":"Only import documents whose Paperless created date is on or after this date (YYYY-MM-DD)","type":"string"}},"type":"object"},"name":"import_paperless"}"#;

const PINNED: [(&str, &str, Mode); 9] = [
    ("room_status", ROOM_STATUS, Mode::ReadOnly),
    ("room_journal_tail", ROOM_JOURNAL_TAIL, Mode::ReadOnly),
    ("room_note_post", ROOM_NOTE_POST, Mode::Write),
    ("room_artifact_list", ROOM_ARTIFACT_LIST, Mode::ReadOnly),
    ("room_artifact_link", ROOM_ARTIFACT_LINK, Mode::Write),
    ("room_run_request", ROOM_RUN_REQUEST, Mode::Write),
    ("room_run_wait", ROOM_RUN_WAIT, Mode::ReadOnly),
    (
        "room_checkpoint_request",
        ROOM_CHECKPOINT_REQUEST,
        Mode::Write,
    ),
    ("import_paperless", IMPORT_PAPERLESS, Mode::Write),
];

/// The recorded catalog's bytes before its closing `]}`, then the pinned tools
/// that are listed in this mode.
fn pinned_catalog(recorded: &str, allow_write: bool) -> String {
    let head = recorded
        .trim_end()
        .strip_suffix("]}")
        .expect("recorded catalog ends with ]}");
    let added: Vec<&str> = PINNED
        .iter()
        .filter(|(_, _, mode)| allow_write || *mode == Mode::ReadOnly)
        .map(|(_, pin, _)| *pin)
        .collect();
    format!("{head},{}]}}", added.join(","))
}

#[test]
fn added_tools_use_the_recorded_key_order_and_annotation_convention() {
    // The whole composed catalog, byte for byte, from literals only.
    assert_eq!(
        additions::tools_list(true).expect("compose"),
        pinned_catalog(RECORDED_READ_WRITE, true)
    );
    assert_eq!(
        additions::tools_list(false).expect("compose"),
        pinned_catalog(RECORDED_READ_ONLY, false)
    );
    for (name, pin, mode) in PINNED {
        let tool: Value = serde_json::from_str(pin).expect("pin is JSON");
        assert_eq!(tool["name"], name);
        assert_eq!(
            tool["annotations"],
            match mode {
                Mode::ReadOnly => json!({"readOnlyHint": true}),
                Mode::Write => json!({}),
            },
            "{name}"
        );
        // No added tool is marked destructive: the journal only appends.
        assert!(!pin.contains("destructiveHint"), "{name}");
    }
    let read_only = additions::tools_list(false).expect("compose");
    assert!(!read_only.contains("room_note_post"));
}

#[test]
fn compose_edge_cases() {
    assert_eq!(
        additions::compose(
            "{\"tools\":[]}\n",
            &[add("room_status", Mode::ReadOnly)],
            false
        )
        .expect("compose"),
        format!("{{\"tools\":[{ROOM_STATUS}]}}")
    );
    // Nothing listed in this mode: the recorded text, trailing newline removed.
    assert_eq!(
        additions::compose(
            "{\"tools\":[{\"name\":\"a\"}]}\n",
            &[add("room_note_post", Mode::Write)],
            false
        )
        .expect("compose"),
        "{\"tools\":[{\"name\":\"a\"}]}"
    );
    assert!(additions::compose("{\"tools\":[}", &[], false).is_err());
}

#[test]
fn admission_follows_the_mode() {
    for (name, mode) in DECLARED {
        assert!(additions::admits(name, true), "{name}");
        assert_eq!(
            additions::admits(name, false),
            *mode == Mode::ReadOnly,
            "{name}"
        );
    }
    // Routing: the journal answers its own tools, this crate the inline ones.
    for (name, _) in &DECLARED[..JOURNAL_TOOLS] {
        assert!(additions::is_journal_tool(name), "{name}");
    }
    assert!(!additions::is_journal_tool("import_paperless"));
    assert!(!additions::is_journal_tool("desk_status"));
    assert!(!additions::admits("desk_status", true));
    assert!(!additions::admits("room_nope", true));
}

fn served_names(args: &[&str]) -> (Vec<String>, String) {
    let sandbox = Sandbox::new("mcp-additions");
    let mut session = Session::start(sandbox.command(args));
    let line = session.raw_request("tools/list", json!({}));
    let frame: Value = serde_json::from_str(&line).expect("frame");
    let names = frame["result"]["tools"]
        .as_array()
        .expect("tools")
        .iter()
        .map(|tool| tool["name"].as_str().expect("name").to_owned())
        .collect();
    let (rest, stderr, code) = session.finish();
    assert_eq!(
        (rest.as_str(), stderr.as_slice(), code),
        ("", &b""[..], Some(0))
    );
    (names, line)
}

#[test]
fn the_process_serves_the_recorded_names_then_the_declared_ones() {
    let (read_only, line) = served_names(&["mcp"]);
    let mut expected = names(RECORDED_READ_ONLY);
    expected.extend(
        DECLARED
            .iter()
            .filter(|(_, mode)| *mode == Mode::ReadOnly)
            .map(|(name, _)| (*name).to_owned()),
    );
    assert_eq!(read_only, expected);
    assert_eq!(
        line.trim_end(),
        format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}}",
            additions::tools_list(false).unwrap()
        )
    );

    let (read_write, _) = served_names(&["mcp", "--allow-write"]);
    let mut expected = names(RECORDED_READ_WRITE);
    expected.extend(DECLARED.iter().map(|(name, _)| (*name).to_owned()));
    assert_eq!(read_write, expected);
}
