//! The tools of the retired `symingest mcp` (desktop#1400, docs/mcp-ingest-migration.md),
//! one process-level test per tool against a temporary document vault. Every test
//! talks to a real `symdesk mcp` over stdio; stdout must carry JSON-RPC frames only.
//!
//! Eleven of the thirteen names are served (ten were already; `import_paperless` is
//! the declared addition of this package). `start_watch` and `stop_watch` are a
//! deliberate omission: their tests pin that they are neither listed nor callable.
#![deny(unsafe_code)]
// Windows is not a supported platform and every process test of this crate is
// gated the same way; nothing here depends on unix beyond that convention.
#![cfg(unix)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "support/mcp_client.rs"]
mod mcp_client;
#[path = "support/paperless_fake.rs"]
mod paperless_fake;

use std::{
    fs,
    path::{Path, PathBuf},
};

use mcp_client::{Sandbox, Session, snapshot, tool_text};
use paperless_fake::{FakeSpec, PaperlessFake};
use serde_json::{Value, json};

/// The 13 tools of `symingest mcp`, with the symdesk tool each one maps to.
const SYMINGEST: [(&str, &str); 13] = [
    ("add_rule", "desk_rules_add"),
    ("delete_rule", "desk_rules_delete"),
    ("import_paperless", "import_paperless"),
    ("ingest_file", "desk_ingest"),
    ("list_jobs", "desk_ingest_jobs"),
    ("list_rules", "desk_rules_list"),
    ("merge_pdf", "desk_merge_pdf"),
    ("reocr", "desk_ingest_reocr"),
    ("retry_job", "desk_ingest_retry"),
    ("rotate_pdf", "desk_rotate_pdf"),
    ("split_pdf", "desk_split_pdf"),
    ("start_watch", ""),
    ("stop_watch", ""),
];
/// Not served on purpose (docs/mcp-ingest-migration.md).
const OMITTED: [&str; 2] = ["start_watch", "stop_watch"];
/// Served without `--allow-write`.
const READ_ONLY: [&str; 2] = ["list_jobs", "list_rules"];

const TOKEN: &str = "fake-paperless-token-0123456789";

struct Fixture {
    sandbox: Sandbox,
    vault: PathBuf,
    path: String,
}

impl Fixture {
    fn new(label: &str) -> Self {
        let sandbox = Sandbox::new(label);
        let vault = sandbox.root.join("vault");
        // The tools shell out: qpdf for the PDF operations, tesseract for the OCR
        // an `ingest: true` merge runs. Give the sandbox exactly their directories
        // (an empty PATH is the sandbox default).
        let mut dirs: Vec<PathBuf> = Vec::new();
        for tool in ["qpdf", "tesseract"] {
            if let Some(dir) = find_on_host_path(tool)
                && !dirs.contains(&dir)
            {
                dirs.push(dir);
            }
        }
        let path = std::env::join_paths(dirs)
            .expect("join PATH")
            .to_string_lossy()
            .into_owned();
        Self {
            sandbox,
            vault,
            path,
        }
    }

    fn cwd(&self) -> PathBuf {
        self.sandbox.root.join("cwd")
    }

    fn command(&self, allow_write: bool, env: &[(&str, &str)]) -> std::process::Command {
        let vault = self.vault.to_str().expect("utf-8 vault path");
        let mut args = vec!["--vault", vault, "mcp"];
        if allow_write {
            args.push("--allow-write");
        }
        let mut command = self.sandbox.command(&args);
        command
            .env(
                "SYMDESK_SIDECAR",
                self.sandbox.root.join("data").join("sidecar.db"),
            )
            .env("PATH", &self.path);
        for (name, value) in env {
            command.env(name, value);
        }
        command
    }

    fn session(&self, allow_write: bool, env: &[(&str, &str)]) -> Session {
        Session::start(self.command(allow_write, env))
    }

    fn write(&self) -> Session {
        self.session(true, &[])
    }
}

fn find_on_host_path(tool: &str) -> Option<PathBuf> {
    std::env::split_paths(&std::env::var_os("PATH")?)
        .find(|dir| dir.is_absolute() && dir.join(tool).is_file())
}

/// A session must end cleanly: every answer was read, nothing else is on stdout,
/// stderr is empty and the exit code is 0.
fn finish_clean(session: Session) {
    let (rest, stderr, code) = session.finish();
    assert_eq!(rest, "", "stdout carried more than the answers");
    assert_eq!(String::from_utf8_lossy(&stderr), "", "stderr is not empty");
    assert_eq!(code, Some(0));
}

/// The decoded JSON text of a successful tool call.
fn ok(session: &mut Session, name: &str, arguments: Value) -> Value {
    let frame = session.call(name, arguments);
    let (text, is_error) = tool_text(&frame);
    assert!(!is_error, "{name} failed: {text}");
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{name}: {error}: {text}"))
}

/// The message of a failed tool call.
fn failed(session: &mut Session, name: &str, arguments: Value) -> String {
    let frame = session.call(name, arguments);
    let (text, is_error) = tool_text(&frame);
    assert!(is_error, "{name} should fail, answered: {text}");
    text
}

fn names(tools: &[Value]) -> Vec<String> {
    tools
        .iter()
        .map(|tool| tool["name"].as_str().expect("name").to_owned())
        .collect()
}

/// A valid PDF with `pages` empty pages (xref offsets computed, no repair needed).
fn pdf(pages: usize) -> Vec<u8> {
    let kids: Vec<String> = (0..pages).map(|page| format!("{} 0 R", 3 + page)).collect();
    let mut objects = vec![
        "<</Type/Catalog/Pages 2 0 R>>".to_owned(),
        format!("<</Type/Pages/Kids[{}]/Count {pages}>>", kids.join(" ")),
    ];
    for _ in 0..pages {
        objects.push("<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Resources<<>>>>".to_owned());
    }
    let mut out = b"%PDF-1.4\n".to_vec();
    let mut offsets = Vec::new();
    for (index, object) in objects.iter().enumerate() {
        offsets.push(out.len());
        out.extend(format!("{} 0 obj\n{object}\nendobj\n", index + 1).bytes());
    }
    let xref = out.len();
    out.extend(format!("xref\n0 {}\n0000000000 65535 f \n", objects.len() + 1).bytes());
    for offset in offsets {
        out.extend(format!("{offset:010} 00000 n \n").bytes());
    }
    out.extend(
        format!(
            "trailer\n<</Size {}/Root 1 0 R>>\nstartxref\n{xref}\n%%EOF\n",
            objects.len() + 1
        )
        .bytes(),
    );
    out
}

fn page_count(fixture: &Fixture, file: &Path) -> usize {
    let output = std::process::Command::new("qpdf")
        .env("PATH", &fixture.path)
        .arg("--show-npages")
        .arg(file)
        .output()
        .expect("run qpdf");
    String::from_utf8_lossy(&output.stdout)
        .trim()
        .parse()
        .unwrap_or_else(|_| panic!("qpdf: {}", String::from_utf8_lossy(&output.stderr)))
}

/// Whether qpdf is installed on the host running the tests.
fn pdf_tools_installed() -> bool {
    find_on_host_path("qpdf").is_some()
}

/// Whether tesseract is installed on the host running the tests: the OCR an
/// `ingest: true` merge runs after it wrote the PDF.
fn ocr_installed() -> bool {
    find_on_host_path("tesseract").is_some()
}

fn vault_notes(fixture: &Fixture) -> Vec<(String, String)> {
    snapshot(&fixture.vault)
        .into_iter()
        .filter(|(name, _)| name.ends_with(".md") && !name.starts_with('.'))
        .map(|(name, bytes)| (name, String::from_utf8_lossy(&bytes).into_owned()))
        .collect()
}

// ------------------------------------------------------------------ catalog

#[test]
fn all_thirteen_symingest_names_are_served_or_deliberately_omitted() {
    let fixture = Fixture::new("ingest-catalog");
    let mut session = fixture.write();
    let served = names(&session.tools());
    finish_clean(session);
    for (name, canonical) in SYMINGEST {
        if OMITTED.contains(&name) {
            assert!(!served.iter().any(|tool| tool == name), "{name} is served");
            assert_eq!(canonical, "");
        } else {
            assert!(served.iter().any(|tool| tool == name), "{name} is missing");
            assert!(
                served.iter().any(|tool| tool == canonical),
                "{canonical} is missing"
            );
        }
    }
    assert_eq!(SYMINGEST.len() - OMITTED.len(), 11);
}

#[test]
fn read_only_mode_serves_only_the_two_read_tools_and_refuses_the_rest() {
    let fixture = Fixture::new("ingest-readonly");
    let mut session = fixture.session(false, &[]);
    let served = names(&session.tools());
    for (name, _) in SYMINGEST {
        assert_eq!(
            served.iter().any(|tool| tool == name),
            READ_ONLY.contains(&name),
            "{name}: listed in read-only mode"
        );
    }
    for (name, _) in SYMINGEST {
        if READ_ONLY.contains(&name) {
            continue;
        }
        let frame = session.call(name, json!({}));
        assert_eq!(frame["error"]["code"], -32601, "{name}: {frame}");
        assert_eq!(
            frame["error"]["message"],
            format!("Unknown tool: {name}"),
            "{name}"
        );
    }
    // Nothing was created: not even the document store.
    assert!(
        !fixture
            .sandbox
            .root
            .join("data/symdesk/symingest.db")
            .exists()
    );
    finish_clean(session);
}

#[test]
fn write_tools_carry_no_read_only_hint_and_the_two_read_tools_do() {
    let fixture = Fixture::new("ingest-annotations");
    let mut session = fixture.write();
    let tools = session.tools();
    finish_clean(session);
    for (name, _) in SYMINGEST {
        if OMITTED.contains(&name) {
            continue;
        }
        let tool = tools
            .iter()
            .find(|tool| tool["name"] == name)
            .unwrap_or_else(|| panic!("{name}"));
        assert_eq!(
            tool["annotations"].get("readOnlyHint") == Some(&json!(true)),
            READ_ONLY.contains(&name),
            "{name}: {}",
            tool["annotations"]
        );
        assert_eq!(tool["inputSchema"]["type"], "object", "{name}");
    }
}

// ------------------------------------------------------- the rules and jobs

#[test]
fn list_rules_lists_the_rules_of_the_vault_in_both_modes() {
    let fixture = Fixture::new("ingest-list-rules");
    let mut session = fixture.write();
    assert_eq!(
        ok(&mut session, "list_rules", json!({})),
        json!({"rules": [], "schema_version": 1})
    );
    let added = ok(
        &mut session,
        "add_rule",
        json!({"pattern": "invoice*", "kind": "tag", "value": "billing"}),
    );
    let listed = ok(&mut session, "list_rules", json!({}));
    assert_eq!(listed["rules"], json!([added["rule"]]));
    finish_clean(session);

    // The same rule is listed by a read-only server over the same store.
    let mut read_only = fixture.session(false, &[]);
    assert_eq!(ok(&mut read_only, "list_rules", json!({})), listed);
    finish_clean(read_only);
}

#[test]
fn add_rule_stores_a_rule_and_requires_all_three_fields() {
    let fixture = Fixture::new("ingest-add-rule");
    let mut session = fixture.write();
    let added = ok(
        &mut session,
        "add_rule",
        json!({"pattern": "invoice*", "kind": "tag", "value": "billing"}),
    );
    assert_eq!(added["schema_version"], 1);
    assert_eq!(added["rule"]["id"], 1);
    assert_eq!(added["rule"]["pattern"], "invoice*");
    assert_eq!(added["rule"]["kind"], "tag");
    assert_eq!(added["rule"]["value"], "billing");
    assert_eq!(
        failed(&mut session, "add_rule", json!({"pattern": "x"})),
        "pattern, kind and value are required"
    );
    finish_clean(session);
}

#[test]
fn delete_rule_removes_the_rule_by_id() {
    let fixture = Fixture::new("ingest-delete-rule");
    let mut session = fixture.write();
    let id = ok(
        &mut session,
        "add_rule",
        json!({"pattern": "tax*", "kind": "tag", "value": "tax"}),
    )["rule"]["id"]
        .clone();
    assert_eq!(
        ok(&mut session, "delete_rule", json!({"id": id})),
        json!({"deleted": true, "id": id, "schema_version": 1})
    );
    assert_eq!(
        ok(&mut session, "list_rules", json!({}))["rules"],
        json!([])
    );
    assert_eq!(
        failed(&mut session, "delete_rule", json!({})),
        "id is required"
    );
    finish_clean(session);
}

#[test]
fn ingest_file_writes_a_note_into_the_vault_and_archives_the_original() {
    let fixture = Fixture::new("ingest-file");
    let source = fixture.cwd().join("note.txt");
    fs::write(&source, "plain text to ingest\n").expect("source");
    let mut session = fixture.write();
    let outcome = ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    assert_eq!(outcome, json!({"path": "note.txt.md"}));
    let notes = vault_notes(&fixture);
    assert_eq!(notes.len(), 1, "{notes:?}");
    assert_eq!(notes[0].0, "note.txt.md");
    assert!(
        notes[0].1.contains("plain text to ingest"),
        "{}",
        notes[0].1
    );
    assert!(
        snapshot(&fixture.vault)
            .keys()
            .any(|name| name.starts_with("archive/ingest/")),
        "the original is archived"
    );
    assert_eq!(
        failed(&mut session, "ingest_file", json!({})),
        "source_path is required"
    );
    finish_clean(session);
}

#[test]
fn list_jobs_lists_the_ingestion_queue_in_both_modes() {
    let fixture = Fixture::new("ingest-list-jobs");
    let source = fixture.cwd().join("note.txt");
    fs::write(&source, "queue me\n").expect("source");
    let mut session = fixture.write();
    assert_eq!(ok(&mut session, "list_jobs", json!({})), json!([]));
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    let jobs = ok(&mut session, "list_jobs", json!({}));
    let jobs = jobs.as_array().expect("jobs");
    assert_eq!(jobs.len(), 1);
    assert_eq!(jobs[0]["status"], "completed");
    assert_eq!(jobs[0]["source_path"], source.to_str().unwrap());
    assert_eq!(jobs[0]["document_id"], 1);
    finish_clean(session);

    let mut read_only = fixture.session(false, &[]);
    assert_eq!(
        ok(&mut read_only, "list_jobs", json!({}))
            .as_array()
            .map(Vec::len),
        Some(1)
    );
    finish_clean(read_only);
}

/// `limit` is read only by the legacy `list_jobs`, and only as an integer (or
/// null, which is no value). A wrong-typed value is a tool error there, as Go's
/// decoder refuses it; the canonical `desk_ingest_jobs` takes no arguments, so
/// the same value is not read and the call answers as without it. This pins
/// HEAD. The base 30ea7665e read no `limit` under either name.
#[test]
fn list_jobs_refuses_a_wrong_typed_limit_and_the_canonical_name_ignores_it() {
    let fixture = Fixture::new("ingest-list-jobs-limit-type");
    let source = fixture.cwd().join("queued.txt");
    fs::write(&source, "queue me\n").expect("source");
    let mut session = fixture.write();
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    let everything = ok(&mut session, "list_jobs", json!({}));
    assert_eq!(everything.as_array().map(Vec::len), Some(1), "{everything}");
    for wrong in [
        json!("ten"),
        json!(1.5),
        json!(1.0),
        json!(true),
        json!([1]),
    ] {
        let message = failed(&mut session, "list_jobs", json!({"limit": wrong.clone()}));
        assert!(message.contains("limit"), "{wrong}: {message}");
    }
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": null})),
        everything
    );
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": 1})),
        everything
    );
    assert_eq!(
        ok(&mut session, "desk_ingest_jobs", json!({"limit": "ten"})),
        ok(&mut session, "desk_ingest_jobs", json!({})),
    );
    assert_eq!(
        ok(&mut session, "desk_ingest_jobs", json!({"limit": "ten"})),
        everything
    );
    finish_clean(session);
}

/// Without a `limit` the legacy `list_jobs` lists every job; the canonical
/// `desk_ingest_jobs` answers the first 100. The base 30ea7665e answered the
/// first 100 under both names.
#[test]
fn list_jobs_without_a_limit_lists_every_job_and_the_canonical_name_the_first_hundred() {
    let fixture = Fixture::new("ingest-list-jobs-pages");
    let mut session = fixture.write();
    for index in 0..101 {
        let source = fixture.cwd().join(format!("queued-{index:03}.txt"));
        fs::write(&source, format!("queue {index}\n")).expect("source");
        ok(
            &mut session,
            "ingest_file",
            json!({"source_path": source.to_str().unwrap()}),
        );
    }
    let count = |session: &mut Session, name: &str| {
        ok(session, name, json!({}))
            .as_array()
            .map(Vec::len)
            .unwrap_or_default()
    };
    assert_eq!(count(&mut session, "list_jobs"), 101);
    assert_eq!(count(&mut session, "desk_ingest_jobs"), 100);
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": 0}))
            .as_array()
            .map(Vec::len),
        Some(101)
    );
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": 150}))
            .as_array()
            .map(Vec::len),
        Some(101)
    );
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": 50}))
            .as_array()
            .map(Vec::len),
        Some(50)
    );
    finish_clean(session);
}

#[test]
fn retry_job_resets_the_job_with_the_given_id() {
    let fixture = Fixture::new("ingest-retry-job");
    let source = fixture.cwd().join("note.txt");
    fs::write(&source, "retry me\n").expect("source");
    let mut session = fixture.write();
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    assert_eq!(
        ok(&mut session, "retry_job", json!({"id": "1"})),
        json!({"status": "ok"})
    );
    // A job id that is not a number is a tool error, not a crash.
    let message = failed(&mut session, "retry_job", json!({"id": "one"}));
    assert!(message.starts_with("invalid job ID"), "{message}");
    finish_clean(session);
}

#[test]
fn reocr_reprocesses_an_ingested_document_by_id() {
    let fixture = Fixture::new("ingest-reocr");
    let source = fixture.cwd().join("note.txt");
    fs::write(&source, "reprocess me\n").expect("source");
    let mut session = fixture.write();
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    let outcome = ok(&mut session, "reocr", json!({"document_id": 1}));
    assert_eq!(outcome["status"], "completed", "{outcome}");
    assert_eq!(outcome["document_id"], 1);
    assert_eq!(
        outcome["output_path"],
        fixture.vault.join("note.txt.md").to_str().unwrap()
    );
    // An unknown document is the legacy `failed` envelope, not a protocol error.
    let missing = ok(&mut session, "reocr", json!({"document_id": 99}));
    assert_eq!(missing["status"], "failed");
    assert_eq!(missing["error"]["code"], "not_found");
    assert_eq!(
        failed(&mut session, "reocr", json!({})),
        "document_id or archive_path is required"
    );
    finish_clean(session);
}

// ---------------------------------------------- the symingest argument names

/// The argument names of the retired `symingest mcp` (its `Register`): a harness
/// configured for it must keep working against `symdesk mcp` (desktop#1400).
#[test]
fn legacy_symingest_argument_names_are_accepted_end_to_end() {
    let fixture = Fixture::new("ingest-legacy-names");
    let (first, second) = (
        fixture.cwd().join("first.txt"),
        fixture.cwd().join("second.txt"),
    );
    fs::write(&first, "first legacy\n").expect("first");
    fs::write(&second, "second legacy\n").expect("second");
    let mut session = fixture.write();
    // ingest_file: `path` is the symingest name of the source.
    assert_eq!(
        ok(
            &mut session,
            "ingest_file",
            json!({"path": first.to_str().unwrap()})
        ),
        json!({"path": "first.txt.md"})
    );
    ok(
        &mut session,
        "ingest_file",
        json!({"path": second.to_str().unwrap()}),
    );
    // list_jobs: `limit` caps the page; without it both jobs are listed.
    assert_eq!(
        ok(&mut session, "list_jobs", json!({"limit": 1}))
            .as_array()
            .map(Vec::len),
        Some(1)
    );
    assert_eq!(
        ok(&mut session, "list_jobs", json!({}))
            .as_array()
            .map(Vec::len),
        Some(2)
    );
    // retry_job: `job_id` is an integer.
    assert_eq!(
        ok(&mut session, "retry_job", json!({"job_id": 1})),
        json!({"status": "ok"})
    );
    // reocr: `lang` is accepted and `vault_path` may name the configured vault.
    let vault = fixture.vault.to_str().unwrap();
    let outcome = ok(
        &mut session,
        "reocr",
        json!({"document_id": 1, "lang": "eng", "vault_path": vault}),
    );
    assert_eq!(outcome["status"], "completed", "{outcome}");
    // delete_rule: `rule_id` is an integer.
    let rule = ok(
        &mut session,
        "add_rule",
        json!({"pattern": "tax*", "kind": "tag", "value": "tax"}),
    )["rule"]["id"]
        .clone();
    assert_eq!(
        ok(&mut session, "delete_rule", json!({"rule_id": rule})),
        json!({"deleted": true, "id": rule, "schema_version": 1})
    );
    assert_eq!(
        ok(&mut session, "list_rules", json!({}))["rules"],
        json!([])
    );
    finish_clean(session);
}

/// The symingest presets of `ingest_file` (`tags`, `category`) reach the note, and
/// the locations are accepted when they name the configured ones.
#[test]
fn legacy_ingest_file_presets_are_applied() {
    let fixture = Fixture::new("ingest-legacy-presets");
    let source = fixture.cwd().join("preset.txt");
    fs::write(&source, "preset body\n").expect("source");
    let mut session = fixture.write();
    let archive = fixture.vault.join("archive").join("ingest");
    let outcome = ok(
        &mut session,
        "ingest_file",
        json!({
            "path": source.to_str().unwrap(),
            "vault_path": fixture.vault.to_str().unwrap(),
            "archive_path": archive.to_str().unwrap(),
            "category": "finance",
            "tags": ["tax", "2024"],
        }),
    );
    assert_eq!(outcome, json!({"path": "preset.txt.md"}));
    let notes = vault_notes(&fixture);
    assert_eq!(notes.len(), 1, "{notes:?}");
    assert!(notes[0].1.contains("finance"), "{}", notes[0].1);
    assert!(notes[0].1.contains("tax"), "{}", notes[0].1);
    let message = failed(
        &mut session,
        "ingest_file",
        json!({"path": source.to_str().unwrap(), "tags": "tax"}),
    );
    assert!(message.contains("tags"), "{message}");
    finish_clean(session);
}

/// A legacy key and its canonical twin that disagree are a tool error naming both;
/// the same value twice is fine.
#[test]
fn legacy_and_canonical_names_that_disagree_are_a_tool_error() {
    let fixture = Fixture::new("ingest-legacy-conflict");
    let (first, second) = (
        fixture.cwd().join("first.txt"),
        fixture.cwd().join("second.txt"),
    );
    fs::write(&first, "first\n").expect("first");
    fs::write(&second, "second\n").expect("second");
    let mut session = fixture.write();
    let message = failed(
        &mut session,
        "ingest_file",
        json!({"source_path": first.to_str().unwrap(), "path": second.to_str().unwrap()}),
    );
    assert!(
        message.contains("source_path") && message.contains("path"),
        "{message}"
    );
    assert_eq!(vault_notes(&fixture), Vec::new(), "nothing was ingested");
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": first.to_str().unwrap()}),
    );
    let message = failed(&mut session, "retry_job", json!({"id": "1", "job_id": 2}));
    assert!(
        message.contains("id") && message.contains("job_id"),
        "{message}"
    );
    assert_eq!(
        ok(&mut session, "retry_job", json!({"id": "1", "job_id": 1})),
        json!({"status": "ok"})
    );
    ok(
        &mut session,
        "add_rule",
        json!({"pattern": "tax*", "kind": "tag", "value": "tax"}),
    );
    let message = failed(&mut session, "delete_rule", json!({"id": 1, "rule_id": 2}));
    assert!(
        message.contains("id") && message.contains("rule_id"),
        "{message}"
    );
    finish_clean(session);
}

/// `vault_path` and `archive_path` name locations the server does not own: a
/// location other than the configured one is refused before anything is written.
#[test]
fn legacy_location_arguments_cannot_point_outside_the_configured_vault() {
    let fixture = Fixture::new("ingest-legacy-locations");
    let source = fixture.cwd().join("note.txt");
    fs::write(&source, "location\n").expect("source");
    let elsewhere = fixture.cwd().join("elsewhere");
    let outside = elsewhere.to_str().unwrap();
    let mut session = fixture.write();
    ok(
        &mut session,
        "ingest_file",
        json!({"source_path": source.to_str().unwrap()}),
    );
    for field in ["vault_path", "archive_path"] {
        let mut arguments = json!({"path": source.to_str().unwrap()});
        arguments[field] = json!(outside);
        let message = failed(&mut session, "ingest_file", arguments);
        assert!(message.contains(field), "{field}: {message}");
    }
    let message = failed(
        &mut session,
        "reocr",
        json!({"document_id": 1, "vault_path": outside}),
    );
    assert!(message.contains("vault_path"), "{message}");
    assert!(!elsewhere.exists(), "nothing was written outside the vault");
    assert_eq!(vault_notes(&fixture).len(), 1);
    finish_clean(session);
}

// ------------------------------------------------------------------ the PDFs

/// The PDF tools need qpdf. Without it on the host they answer a tool error
/// naming the missing tool; that is asserted instead.
fn without_pdf_tools(session: &mut Session, name: &str, arguments: Value) {
    let message = failed(session, name, arguments);
    assert!(message.contains("not found in PATH"), "{name}: {message}");
}

/// An `ingest: true` merge runs the OCR as well, and that needs tesseract. Without
/// it on the host the call answers a tool error naming the missing tool; that is
/// asserted instead.
fn without_ocr_tool(session: &mut Session, name: &str, arguments: Value) {
    let message = failed(session, name, arguments);
    assert!(
        message.contains("tesseract not found on PATH"),
        "{name}: {message}"
    );
}

#[test]
fn split_pdf_splits_a_pdf_after_the_given_page() {
    let fixture = Fixture::new("ingest-split-pdf");
    // The legacy PDF tool names read and write only inside the configured vault.
    fs::create_dir_all(&fixture.vault).expect("vault");
    let input = fixture.vault.join("a.pdf");
    fs::write(&input, pdf(3)).expect("pdf");
    let out = fixture.vault.join("out");
    let mut session = fixture.write();
    let arguments = json!({
        "input": input.to_str().unwrap(),
        "at": "1",
        "output_dir": out.to_str().unwrap(),
    });
    if pdf_tools_installed() {
        let outcome = ok(&mut session, "split_pdf", arguments);
        let parts = outcome["parts"].as_array().expect("parts");
        assert_eq!(parts.len(), 2, "{outcome}");
        let counts: Vec<usize> = parts
            .iter()
            .map(|part| page_count(&fixture, Path::new(part.as_str().unwrap())))
            .collect();
        assert_eq!(counts, [1, 2]);
        assert_eq!(fs::read(&input).unwrap(), pdf(3), "the input is untouched");
    } else {
        without_pdf_tools(&mut session, "split_pdf", arguments);
    }
    assert_eq!(
        failed(&mut session, "split_pdf", json!({})),
        "input, at and output_dir are required"
    );
    finish_clean(session);
}

#[test]
fn merge_pdf_merges_pdfs_into_one() {
    let fixture = Fixture::new("ingest-merge-pdf");
    fs::create_dir_all(&fixture.vault).expect("vault");
    let (a, b) = (fixture.vault.join("a.pdf"), fixture.vault.join("b.pdf"));
    fs::write(&a, pdf(3)).expect("pdf");
    fs::write(&b, pdf(2)).expect("pdf");
    let merged = fixture.vault.join("merged.pdf");
    let mut session = fixture.write();
    let arguments = json!({
        "inputs": [a.to_str().unwrap(), b.to_str().unwrap()],
        "output": merged.to_str().unwrap(),
    });
    if pdf_tools_installed() {
        let outcome = ok(&mut session, "merge_pdf", arguments);
        assert_eq!(outcome, json!({"output": merged.to_str().unwrap()}));
        assert_eq!(page_count(&fixture, &merged), 5);
    } else {
        without_pdf_tools(&mut session, "merge_pdf", arguments);
    }
    let message = failed(&mut session, "merge_pdf", json!({}));
    assert!(!message.is_empty());
    finish_clean(session);
}

#[test]
fn rotate_pdf_writes_a_rotated_copy_and_keeps_the_input() {
    let fixture = Fixture::new("ingest-rotate-pdf");
    fs::create_dir_all(&fixture.vault).expect("vault");
    let input = fixture.vault.join("a.pdf");
    fs::write(&input, pdf(2)).expect("pdf");
    let rotated = fixture.vault.join("rotated.pdf");
    let mut session = fixture.write();
    let arguments = json!({
        "input": input.to_str().unwrap(),
        "output": rotated.to_str().unwrap(),
        "degrees": 90,
    });
    if pdf_tools_installed() {
        let outcome = ok(&mut session, "rotate_pdf", arguments);
        assert_eq!(outcome, json!({"output": rotated.to_str().unwrap()}));
        assert_eq!(page_count(&fixture, &rotated), 2);
        let bytes = fs::read(&rotated).expect("rotated pdf");
        assert!(
            String::from_utf8_lossy(&bytes).contains("/Rotate 90"),
            "the pages carry /Rotate 90"
        );
        assert_eq!(fs::read(&input).unwrap(), pdf(2), "the input is untouched");
    } else {
        without_pdf_tools(&mut session, "rotate_pdf", arguments);
    }
    finish_clean(session);
}

// ------------------------------------------- the symingest PDF argument names

fn text(path: &Path) -> String {
    path.to_str().expect("utf-8 path").to_owned()
}

/// A PDF of `pages` pages written into the vault; the tools may use it there.
fn vault_pdf(fixture: &Fixture, name: &str, pages: usize) -> PathBuf {
    fs::create_dir_all(&fixture.vault).expect("vault");
    let path = fixture.vault.join(name);
    fs::write(&path, pdf(pages)).expect("pdf");
    path
}

/// symingest's `split_pdf`, `merge_pdf` and `rotate_pdf` take `input_path`,
/// `split_at`, `input_paths`, `output_path` and `ingest` (the Go structs of
/// `ingest/internal/mcp/pdf_tools.go`). Each is accepted as a synonym of the
/// symdesk argument it stands for.
#[test]
fn legacy_pdf_argument_names_are_accepted_end_to_end() {
    let fixture = Fixture::new("ingest-legacy-pdf-names");
    let input = vault_pdf(&fixture, "in.pdf", 3);
    let other = vault_pdf(&fixture, "other.pdf", 2);
    let parts = fixture.vault.join("parts");
    let merged = fixture.vault.join("merged.pdf");
    let rotated = fixture.vault.join("rotated.pdf");
    let mut session = fixture.write();
    if pdf_tools_installed() {
        let split = ok(
            &mut session,
            "split_pdf",
            json!({"input_path": text(&input), "split_at": "1", "output_dir": text(&parts)}),
        );
        let outputs = split["parts"].as_array().expect("parts");
        assert_eq!(outputs.len(), 2, "{split}");
        assert_eq!(
            page_count(&fixture, Path::new(outputs[0].as_str().unwrap())),
            1
        );
        assert_eq!(
            page_count(&fixture, Path::new(outputs[1].as_str().unwrap())),
            2
        );

        let merge = ok(
            &mut session,
            "merge_pdf",
            json!({"input_paths": [text(&input), text(&other)], "output_path": text(&merged)}),
        );
        assert_eq!(merge, json!({"output": text(&merged)}));
        assert_eq!(page_count(&fixture, &merged), 5);

        let rotate = ok(
            &mut session,
            "rotate_pdf",
            json!({"input_path": text(&input), "output_path": text(&rotated), "degrees": 90, "pages": "1"}),
        );
        assert_eq!(rotate, json!({"output": text(&rotated)}));
        assert_eq!(page_count(&fixture, &rotated), 3);
        assert_eq!(fs::read(&input).unwrap(), pdf(3), "the input is untouched");
    } else {
        without_pdf_tools(
            &mut session,
            "split_pdf",
            json!({"input_path": text(&input), "split_at": "1", "output_dir": text(&parts)}),
        );
    }
    finish_clean(session);
}

/// Go allowed any path; the legacy names keep the paths inside the vault. A link
/// inside the vault that leads out is refused too.
#[test]
fn legacy_pdf_paths_outside_the_vault_are_refused() {
    let fixture = Fixture::new("ingest-legacy-pdf-containment");
    let outside = fixture.cwd().join("outside.pdf");
    fs::write(&outside, pdf(2)).expect("outside pdf");
    let inside_out = fixture.vault.join("rotated.pdf");
    let mut session = fixture.write();
    let message = failed(
        &mut session,
        "rotate_pdf",
        json!({"input_path": text(&outside), "output_path": text(&inside_out), "degrees": 90}),
    );
    assert!(
        message.contains("must be inside the configured vault"),
        "{message}"
    );
    let message = failed(
        &mut session,
        "rotate_pdf",
        json!({"input_path": text(&vault_pdf(&fixture, "in.pdf", 1)), "output_path": text(&fixture.cwd().join("out.pdf")), "degrees": 90}),
    );
    assert!(
        message.contains("must be inside the configured vault"),
        "{message}"
    );
    let message = failed(
        &mut session,
        "merge_pdf",
        json!({"input_paths": [text(&outside), text(&outside)], "output_path": text(&inside_out)}),
    );
    assert!(
        message.contains("must be inside the configured vault"),
        "{message}"
    );
    assert!(
        !fixture.cwd().join("out.pdf").exists(),
        "nothing was written outside"
    );
    #[cfg(unix)]
    {
        let link = fixture.vault.join("escape");
        std::os::unix::fs::symlink(fixture.cwd(), &link).expect("link");
        let message = failed(
            &mut session,
            "rotate_pdf",
            json!({"input_path": text(&vault_pdf(&fixture, "in2.pdf", 1)), "output_path": text(&link.join("out.pdf")), "degrees": 90}),
        );
        assert!(
            message.contains("must be inside the configured vault"),
            "{message}"
        );
        assert!(
            !fixture.cwd().join("out.pdf").exists(),
            "a link did not lead out"
        );
    }
    finish_clean(session);
}

/// A legacy name and its symdesk name given together must agree.
#[test]
fn legacy_and_symdesk_pdf_names_that_disagree_are_a_tool_error() {
    let fixture = Fixture::new("ingest-legacy-pdf-conflict");
    let a = vault_pdf(&fixture, "a.pdf", 1);
    let b = vault_pdf(&fixture, "b.pdf", 1);
    let out = fixture.vault.join("out.pdf");
    let mut session = fixture.write();
    let message = failed(
        &mut session,
        "rotate_pdf",
        json!({"input_path": text(&a), "input": text(&b), "output_path": text(&out), "degrees": 90}),
    );
    assert!(message.contains("input and input_path differ"), "{message}");
    let message = failed(
        &mut session,
        "merge_pdf",
        json!({"input_paths": [text(&a), text(&b)], "inputs": [text(&b), text(&a)], "output_path": text(&out)}),
    );
    assert!(
        message.contains("inputs and input_paths differ"),
        "{message}"
    );
    finish_clean(session);
}

/// `ingest: true` ingests the generated PDF into the vault, as Go did. That runs the
/// OCR too, so it needs tesseract on the host as well as qpdf.
#[test]
fn legacy_pdf_ingest_flag_ingests_the_generated_pdf() {
    let fixture = Fixture::new("ingest-legacy-pdf-ingest");
    let a = vault_pdf(&fixture, "a.pdf", 1);
    let b = vault_pdf(&fixture, "b.pdf", 1);
    let merged = fixture.vault.join("merged.pdf");
    let mut session = fixture.write();
    let arguments =
        json!({"input_paths": [text(&a), text(&b)], "output_path": text(&merged), "ingest": true});
    if !pdf_tools_installed() {
        without_pdf_tools(&mut session, "merge_pdf", arguments);
    } else if !ocr_installed() {
        without_ocr_tool(&mut session, "merge_pdf", arguments);
        assert!(
            vault_notes(&fixture).is_empty(),
            "a failed OCR left a note behind"
        );
    } else {
        let outcome = ok(&mut session, "merge_pdf", arguments);
        let ingested = outcome["ingested_paths"]
            .as_array()
            .expect("ingested_paths");
        assert_eq!(ingested.len(), 1, "{outcome}");
        let note = ingested[0].as_str().expect("note path");
        assert!(
            fixture.vault.join(note).is_file(),
            "the note exists: {note}"
        );
    }
    finish_clean(session);
}

/// Without `output_dir` the legacy split writes `<input without extension>.parts`.
#[test]
fn legacy_split_pdf_without_output_dir_writes_next_to_the_input() {
    let fixture = Fixture::new("ingest-legacy-pdf-default-dir");
    let input = vault_pdf(&fixture, "doc.pdf", 3);
    let mut session = fixture.write();
    if pdf_tools_installed() {
        let outcome = ok(
            &mut session,
            "split_pdf",
            json!({"input_path": text(&input), "split_at": "1"}),
        );
        let outputs = outcome["parts"].as_array().expect("parts");
        assert_eq!(outputs.len(), 2, "{outcome}");
        let directory = fixture.vault.join("doc.parts");
        for part in outputs {
            assert!(
                Path::new(part.as_str().unwrap()).starts_with(&directory),
                "{part}"
            );
        }
    } else {
        without_pdf_tools(
            &mut session,
            "split_pdf",
            json!({"input_path": text(&input), "split_at": "1"}),
        );
    }
    finish_clean(session);
}

/// A legacy tool name keeps its paths in the vault whatever argument names the
/// call uses: the symdesk names on `split_pdf`, `merge_pdf` and `rotate_pdf` are
/// refused outside the vault, `..` included, and nothing is written there.
#[test]
fn legacy_tool_names_with_symdesk_arguments_keep_their_paths_in_the_vault() {
    let fixture = Fixture::new("ingest-legacy-tool-symdesk-args");
    fs::create_dir_all(&fixture.vault).expect("vault");
    let outside = fixture.cwd().join("outside.pdf");
    fs::write(&outside, pdf(3)).expect("outside pdf");
    // The same file, reached through the vault and a `..` element.
    let through_dots = format!("{}/../cwd/outside.pdf", text(&fixture.vault));
    let parts = fixture.cwd().join("parts");
    let out = fixture.cwd().join("out.pdf");
    let mut session = fixture.write();
    let mut cases = vec![
        (
            "merge_pdf",
            json!({"inputs": [text(&outside), text(&outside)], "output": text(&out)}),
        ),
        (
            "rotate_pdf",
            json!({"input": text(&outside), "output": text(&out), "degrees": 90}),
        ),
    ];
    if pdf_tools_installed() {
        cases.extend([
            (
                "split_pdf",
                json!({"input": text(&outside), "at": "1", "output_dir": text(&parts)}),
            ),
            ("split_pdf", json!({"input": text(&outside), "at": "1"})),
            (
                "split_pdf",
                json!({"input": through_dots, "at": "1", "output_dir": text(&parts)}),
            ),
        ]);
    }
    for (name, arguments) in cases {
        let message = failed(&mut session, name, arguments);
        assert!(
            message.contains("must be inside the configured vault"),
            "{name}: {message}"
        );
    }
    assert!(!parts.exists(), "nothing was written outside the vault");
    assert!(!out.exists(), "nothing was written outside the vault");
    finish_clean(session);
}

/// With the symdesk names, a legacy tool name works inside the vault. Without
/// `output_dir` its `split_pdf` writes `<input without extension>.parts`, the
/// directory symingest used, inside the vault.
#[test]
fn legacy_tool_names_with_symdesk_arguments_work_inside_the_vault() {
    let fixture = Fixture::new("ingest-legacy-tool-symdesk-inside");
    let input = vault_pdf(&fixture, "doc.pdf", 3);
    let other = vault_pdf(&fixture, "other.pdf", 2);
    let mut session = fixture.write();
    if pdf_tools_installed() {
        let explicit = fixture.vault.join("explicit");
        let split = ok(
            &mut session,
            "split_pdf",
            json!({"input": text(&input), "at": "1", "output_dir": text(&explicit)}),
        );
        assert_eq!(
            split["parts"].as_array().expect("parts").len(),
            2,
            "{split}"
        );

        let split = ok(
            &mut session,
            "split_pdf",
            json!({"input": text(&input), "at": "2"}),
        );
        let outputs = split["parts"].as_array().expect("parts");
        assert_eq!(outputs.len(), 2, "{split}");
        let directory = fixture.vault.join("doc.parts");
        for part in outputs {
            assert!(
                Path::new(part.as_str().unwrap()).starts_with(&directory),
                "{part}"
            );
        }

        let merged = fixture.vault.join("merged.pdf");
        let merge = ok(
            &mut session,
            "merge_pdf",
            json!({"inputs": [text(&input), text(&other)], "output": text(&merged)}),
        );
        assert_eq!(merge, json!({"output": text(&merged)}));
        assert_eq!(page_count(&fixture, &merged), 5);

        let rotated = fixture.vault.join("rotated.pdf");
        ok(
            &mut session,
            "rotate_pdf",
            json!({"input": text(&input), "output": text(&rotated), "degrees": 90}),
        );
        assert_eq!(page_count(&fixture, &rotated), 3);
    } else {
        without_pdf_tools(
            &mut session,
            "split_pdf",
            json!({"input": text(&input), "at": "1"}),
        );
    }
    finish_clean(session);
}

/// The canonical `desk_*` names keep their rules: with the symdesk arguments a
/// path outside the vault is used as given, as before; a legacy argument name on
/// a canonical name keeps the vault rule, as before.
#[test]
fn canonical_pdf_names_keep_their_containment_rules() {
    let fixture = Fixture::new("ingest-canonical-pdf-containment");
    let outside = fixture.cwd().join("outside.pdf");
    fs::write(&outside, pdf(2)).expect("outside pdf");
    let rotated = fixture.cwd().join("rotated.pdf");
    let mut session = fixture.write();
    let arguments = json!({"input": text(&outside), "output": text(&rotated), "degrees": 90});
    if pdf_tools_installed() {
        let outcome = ok(&mut session, "desk_rotate_pdf", arguments);
        assert_eq!(outcome, json!({"output": text(&rotated)}));
        assert_eq!(page_count(&fixture, &rotated), 2);
    } else {
        without_pdf_tools(&mut session, "desk_rotate_pdf", arguments);
    }
    let message = failed(
        &mut session,
        "desk_rotate_pdf",
        json!({"input_path": text(&outside), "output_path": text(&fixture.cwd().join("x.pdf")), "degrees": 90}),
    );
    assert!(
        message.contains("must be inside the configured vault"),
        "{message}"
    );
    finish_clean(session);
}

// ---------------------------------------------------------- import_paperless

fn paperless(documents: &[(i64, &str, &str)]) -> PaperlessFake {
    let docs: Vec<Value> = documents
        .iter()
        .map(|(id, title, created)| {
            json!({
                "id": id,
                "title": title,
                "original_file_name": format!("doc-{id}.txt"),
                "mime_type": "text/plain",
                "file_type": ".txt",
                "created": format!("{created}T09:00:00Z"),
                "created_date": created,
                "added": format!("{created}T09:05:00Z"),
                "modified": format!("{created}T09:10:00Z"),
                "page_count": 1,
            })
        })
        .collect();
    let files: serde_json::Map<String, Value> = documents
        .iter()
        .map(|(id, title, _)| {
            (
                id.to_string(),
                json!({
                    "content_type": "text/plain; charset=utf-8",
                    "body": format!("{title}\nmarker-paperless-{id}\n"),
                }),
            )
        })
        .collect();
    PaperlessFake::start(
        serde_json::from_value::<FakeSpec>(json!({
            "token": TOKEN,
            "documents": docs,
            "entities": {"tags": [], "correspondents": [], "document_types": [], "storage_paths": []},
            "files": files,
        }))
        .expect("fake spec"),
    )
}

/// `paperless` with one document per page and `next` links naming `next_base`.
fn paperless_with_next(next_base: String) -> PaperlessFake {
    let docs: Vec<Value> = THREE
        .iter()
        .map(|(id, title, created)| {
            json!({
                "id": id,
                "title": title,
                "original_file_name": format!("doc-{id}.txt"),
                "mime_type": "text/plain",
                "file_type": ".txt",
                "created": format!("{created}T09:00:00Z"),
                "created_date": created,
                "added": format!("{created}T09:05:00Z"),
                "modified": format!("{created}T09:10:00Z"),
                "page_count": 1,
            })
        })
        .collect();
    PaperlessFake::start(
        serde_json::from_value::<FakeSpec>(json!({
            "token": TOKEN,
            "page_size": 1,
            "documents": docs,
            "entities": {},
            "files": {},
            "next_base": next_base,
        }))
        .expect("fake spec"),
    )
}

const THREE: [(i64, &str, &str); 3] = [
    (1, "Invoice March", "2024-03-05"),
    (2, "Letter February", "2024-02-10"),
    (3, "Receipt January", "2024-01-15"),
];

fn marker_notes(fixture: &Fixture) -> Vec<String> {
    let mut found: Vec<String> = vault_notes(fixture)
        .into_iter()
        .flat_map(|(_, text)| {
            text.lines()
                .filter(|line| line.starts_with("marker-paperless-"))
                .map(str::to_owned)
                .collect::<Vec<_>>()
        })
        .collect();
    found.sort();
    found
}

/// The environment of a server that is configured for the fake instance: the URL
/// and the reference of the token, resolved from a variable only the server sees.
fn configured<'a>(fake: &'a PaperlessFake, token: &'a str) -> [(&'a str, &'a str); 3] {
    [
        ("PAPERLESS_URL", fake.url.as_str()),
        ("SYMDESK_PAPERLESS_TOKEN_REF", "env://TEST_PAPERLESS_TOKEN"),
        ("TEST_PAPERLESS_TOKEN", token),
    ]
}

#[test]
fn import_paperless_imports_documents_with_a_token_reference() {
    let fixture = Fixture::new("ingest-paperless");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let outcome = ok(&mut session, "import_paperless", json!({}));
    assert_eq!(outcome["status"], "success", "{outcome}");
    assert_eq!(outcome["total"], 3);
    assert_eq!(outcome["imported"], 3);
    assert_eq!(outcome["failed"], 0);
    assert_eq!(
        marker_notes(&fixture),
        [
            "marker-paperless-1",
            "marker-paperless-2",
            "marker-paperless-3"
        ]
    );
    // Resumable: a second run imports nothing new.
    let again = ok(&mut session, "import_paperless", json!({}));
    assert_eq!(
        (again["imported"].clone(), again["failed"].clone()),
        (json!(0), json!(0))
    );
    assert_eq!(marker_notes(&fixture).len(), 3);
    finish_clean(session);
}

#[test]
fn import_paperless_dry_run_changes_nothing() {
    let fixture = Fixture::new("ingest-paperless-dry");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let before = snapshot(&fixture.vault);
    let outcome = ok(&mut session, "import_paperless", json!({"dry_run": true}));
    assert_eq!(outcome["status"], "success", "{outcome}");
    assert_eq!(outcome["total"], 3);
    assert_eq!(outcome["imported"], 0);
    assert_eq!(snapshot(&fixture.vault), before, "the vault is untouched");
    finish_clean(session);
}

#[test]
fn import_paperless_ids_limit_and_since_select_documents() {
    let fixture = Fixture::new("ingest-paperless-select");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let base = |extra: Value| {
        let mut arguments = json!({"dry_run": true});
        for (key, value) in extra.as_object().expect("object") {
            arguments[key] = value.clone();
        }
        arguments
    };
    let by_ids = ok(&mut session, "import_paperless", base(json!({"ids": [2]})));
    assert_eq!(by_ids["selected_ids"], json!([2]), "{by_ids}");
    // The explicit-id path reads `GET /api/documents/<id>/` of the fake.
    assert!(
        fake.take()
            .iter()
            .any(|request| request.starts_with("GET /api/documents/2/")),
        "the fake's by-id branch was not reached"
    );
    let by_text = ok(
        &mut session,
        "import_paperless",
        base(json!({"ids": "1,3"})),
    );
    assert_eq!(by_text["total"], 2, "{by_text}");
    let limited = ok(&mut session, "import_paperless", base(json!({"limit": 1})));
    assert_eq!(limited["selected_ids"], json!([1]), "{limited}");
    let since = ok(
        &mut session,
        "import_paperless",
        base(json!({"since": "2024-03-01"})),
    );
    assert_eq!(since["total"], 1, "{since}");
    assert!(
        failed(
            &mut session,
            "import_paperless",
            base(json!({"since": "yesterday"}))
        )
        .starts_with("invalid since date")
    );
    assert_eq!(
        failed(&mut session, "import_paperless", base(json!({"limit": -1}))),
        "limit must be zero or positive"
    );
    assert!(
        failed(
            &mut session,
            "import_paperless",
            base(json!({"ids": ["x"]}))
        )
        .starts_with("invalid ids")
    );
    finish_clean(session);
}

#[test]
fn import_paperless_reads_the_url_from_the_configuration_and_the_default_token_reference() {
    let fixture = Fixture::new("ingest-paperless-default");
    let fake = paperless(&THREE);
    // Configuration variable for the URL, the default reference for the token.
    let mut session = fixture.session(
        true,
        &[
            ("SYMINGEST_PAPERLESS_BASE_URL", fake.url.as_str()),
            ("PAPERLESS_TOKEN", TOKEN),
        ],
    );
    let outcome = ok(&mut session, "import_paperless", json!({"ids": [1]}));
    assert_eq!(outcome["imported"], 1, "{outcome}");
    assert_eq!(marker_notes(&fixture), ["marker-paperless-1"]);
    // Repeating the configured URL is accepted (a trailing slash does not matter).
    let repeated = ok(
        &mut session,
        "import_paperless",
        json!({"ids": [1], "base_url": format!("{}/", fake.url), "dry_run": true}),
    );
    assert_eq!(repeated["status"], "success");
    finish_clean(session);
}

#[test]
fn import_paperless_needs_a_configured_instance_and_a_resolvable_token() {
    let fixture = Fixture::new("ingest-paperless-unconfigured");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &[]);
    let message = failed(&mut session, "import_paperless", json!({}));
    assert!(
        message.starts_with("no Paperless instance configured"),
        "{message}"
    );
    finish_clean(session);

    let mut session = fixture.session(true, &[("PAPERLESS_URL", fake.url.as_str())]);
    let message = failed(&mut session, "import_paperless", json!({}));
    assert!(message.contains("PAPERLESS_TOKEN"), "{message}");
    assert_eq!(fake.take(), Vec::<String>::new(), "no request was made");
    finish_clean(session);
}

#[test]
fn import_paperless_refuses_a_token_argument_and_another_instance() {
    let fixture = Fixture::new("ingest-paperless-exfiltration");
    let (fake, elsewhere) = (paperless(&THREE), paperless(&THREE));
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    // The raw token the old tool took: refused, never echoed, nothing sent.
    let message = failed(&mut session, "import_paperless", json!({"token": TOKEN}));
    assert!(message.starts_with("token is not accepted"), "{message}");
    assert!(
        !message.contains(TOKEN),
        "the raw token is echoed: {message}"
    );
    // A secret reference as the argument is refused as well: the call does not
    // choose which secret leaves the server.
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"token": "env://TEST_PAPERLESS_TOKEN"}),
    );
    assert!(message.starts_with("token is not accepted"), "{message}");
    // Another instance would receive the server's token: refused before any request.
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"base_url": elsewhere.url}),
    );
    assert!(message.starts_with("base_url differs"), "{message}");
    assert_eq!(fake.take(), Vec::<String>::new(), "no request was made");
    assert_eq!(
        elsewhere.take(),
        Vec::<String>::new(),
        "no request was made"
    );
    assert_eq!(marker_notes(&fixture), Vec::<String>::new());
    finish_clean(session);
}

/// The refusal matches keys the way the decoder does (case-insensitively), so
/// `TOKEN` or `Vault_Path` cannot slip past the check the decoder would honour.
#[test]
fn import_paperless_refuses_a_refused_key_whatever_its_case() {
    let fixture = Fixture::new("ingest-paperless-case");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let message = failed(&mut session, "import_paperless", json!({"TOKEN": TOKEN}));
    assert!(message.starts_with("token is not accepted"), "{message}");
    let location = fixture.cwd().join("elsewhere");
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"Vault_Path": location.to_str().unwrap()}),
    );
    assert!(
        message.starts_with("vault_path is not supported"),
        "{message}"
    );
    assert_eq!(fake.take(), Vec::<String>::new(), "no request was made");
    assert!(!location.exists());
    finish_clean(session);
}

#[test]
fn import_paperless_never_leaks_a_resolved_token() {
    let fixture = Fixture::new("ingest-paperless-canary");
    let fake = paperless(&THREE);
    let wrong = "wrong-token-canary-9f3a1c";
    let mut session = fixture.session(true, &configured(&fake, wrong));
    let message = failed(&mut session, "import_paperless", json!({}));
    assert!(!message.contains(wrong), "{message}");
    assert!(!message.contains(TOKEN), "{message}");
    // The importer did reach the instance with the wrong token and was refused.
    assert!(!fake.take().is_empty());
    let (rest, stderr, code) = session.finish();
    assert_eq!((rest.as_str(), code), ("", Some(0)));
    assert!(
        !String::from_utf8_lossy(&stderr).contains(wrong),
        "stderr carries the token"
    );

    // An unresolvable reference names the reference, never a value.
    let mut session = fixture.session(
        true,
        &[
            ("PAPERLESS_URL", fake.url.as_str()),
            (
                "SYMDESK_PAPERLESS_TOKEN_REF",
                "env://NO_SUCH_TOKEN_VARIABLE",
            ),
        ],
    );
    let message = failed(&mut session, "import_paperless", json!({}));
    assert!(message.contains("NO_SUCH_TOKEN_VARIABLE"), "{message}");
    finish_clean(session);
}

#[test]
fn import_paperless_does_not_take_locations_from_the_caller() {
    let fixture = Fixture::new("ingest-paperless-locations");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    for field in ["vault_path", "archive_path", "db_path", "report_path"] {
        let mut arguments = json!({});
        arguments[field] = json!(fixture.cwd().join("elsewhere").to_str().unwrap());
        let message = failed(&mut session, "import_paperless", arguments);
        assert!(message.contains(field), "{field}: {message}");
    }
    assert_eq!(fake.take(), Vec::<String>::new(), "no request was made");
    assert!(!fixture.cwd().join("elsewhere").exists());
    finish_clean(session);
}

/// A `next` link of the instance naming another host gets no request and no token.
#[test]
fn import_paperless_does_not_follow_a_next_link_to_another_host() {
    let fixture = Fixture::new("ingest-paperless-next");
    let elsewhere = paperless(&THREE);
    let other = elsewhere.url.replacen("127.0.0.1", "localhost", 1);
    let instance = paperless_with_next(other);
    let mut session = fixture.session(true, &configured(&instance, TOKEN));
    let message = failed(&mut session, "import_paperless", json!({}));
    assert!(message.contains("origin"), "{message}");
    assert_eq!(
        elsewhere.take(),
        Vec::<String>::new(),
        "the token went elsewhere"
    );
    assert_eq!(marker_notes(&fixture), Vec::<String>::new());
    finish_clean(session);
}

// ------------------------------------------------- the bounded paperless import

/// A fake with `count` documents, one per page, and `delay_ms` per request.
fn slow_paperless(count: i64, delay_ms: u64) -> PaperlessFake {
    let docs: Vec<(i64, String, String)> = (1..=count)
        .map(|id| {
            (
                id,
                format!("Slow {id}"),
                format!("2024-01-{:02}", (id % 27) + 1),
            )
        })
        .collect();
    let rows: Vec<Value> = docs
        .iter()
        .map(|(id, title, created)| {
            json!({
                "id": id,
                "title": title,
                "original_file_name": format!("doc-{id}.txt"),
                "mime_type": "text/plain",
                "file_type": ".txt",
                "created": format!("{created}T09:00:00Z"),
                "created_date": created,
                "added": format!("{created}T09:05:00Z"),
                "modified": format!("{created}T09:10:00Z"),
                "page_count": 1,
            })
        })
        .collect();
    let files: serde_json::Map<String, Value> = docs
        .iter()
        .map(|(id, title, _)| {
            (
                id.to_string(),
                json!({
                    "content_type": "text/plain; charset=utf-8",
                    "body": format!("{title}\nmarker-paperless-{id}\n"),
                }),
            )
        })
        .collect();
    PaperlessFake::start(
        serde_json::from_value::<FakeSpec>(json!({
            "token": TOKEN,
            "page_size": 1,
            "delay_ms": delay_ms,
            "documents": rows,
            "entities": {"tags": [], "correspondents": [], "document_types": [], "storage_paths": []},
            "files": files,
        }))
        .expect("fake spec"),
    )
}

/// A deadline stops the import with a partial report; a rerun completes it
/// without importing any document twice.
#[test]
fn import_paperless_stops_at_its_deadline_and_a_rerun_completes_it() {
    let fixture = Fixture::new("ingest-paperless-deadline");
    let fake = slow_paperless(8, 150);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let started = std::time::Instant::now();
    let first = ok(
        &mut session,
        "import_paperless",
        json!({"deadline_seconds": 1}),
    );
    assert_eq!(first["status"], "success", "{first}");
    assert_eq!(first["interrupted"], true, "{first}");
    assert_eq!(first["reason"], "deadline", "{first}");
    let first_imported = first["imported"].as_i64().expect("imported");
    assert!(first_imported < 8, "the deadline did not bite: {first}");
    assert!(
        started.elapsed() < std::time::Duration::from_secs(30),
        "the call ran for {:?}",
        started.elapsed()
    );
    // The rerun imports the rest and skips what the first run recorded.
    let second = ok(&mut session, "import_paperless", json!({}));
    assert_eq!(second["interrupted"], Value::Null, "{second}");
    assert_eq!(
        first_imported + second["imported"].as_i64().expect("imported"),
        8,
        "{first} {second}"
    );
    let notes = marker_notes(&fixture);
    assert_eq!(notes.len(), 8, "{notes:?}");
    let mut unique = notes.clone();
    unique.dedup();
    assert_eq!(unique.len(), 8, "a document was imported twice: {notes:?}");
    finish_clean(session);
}

/// An out-of-range deadline is a tool error before anything is sent.
#[test]
fn import_paperless_refuses_a_deadline_beyond_the_cap() {
    let fixture = Fixture::new("ingest-paperless-cap");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"deadline_seconds": 1_000_000}),
    );
    assert!(message.starts_with("deadline_seconds must be"), "{message}");
    assert_eq!(fake.take(), Vec::<String>::new(), "no request was made");
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"deadline_seconds": -5}),
    );
    assert!(message.starts_with("deadline_seconds must be"), "{message}");
    finish_clean(session);
}

/// `ids` is capped at 1000 entries with a clear error.
#[test]
fn import_paperless_caps_the_number_of_ids() {
    let fixture = Fixture::new("ingest-paperless-ids-cap");
    let fake = paperless(&THREE);
    let mut session = fixture.session(true, &configured(&fake, TOKEN));
    let many: Vec<i64> = (1..=1001).collect();
    let message = failed(
        &mut session,
        "import_paperless",
        json!({"ids": many, "dry_run": true}),
    );
    assert!(message.contains("at most 1000"), "{message}");
    finish_clean(session);
}

/// A closed stdout ends a running import. The write of the answer fails, the
/// process ends by SIGPIPE as Go does, and the import stops before it has
/// imported the whole instance.
#[test]
fn a_closed_stdout_ends_a_running_import() {
    use std::{
        io::{BufRead, BufReader, Write},
        process::Stdio,
        time::{Duration, Instant},
    };
    let fixture = Fixture::new("ingest-paperless-closed-stdout");
    let fake = slow_paperless(60, 150);
    let mut command = fixture.command(true, &configured(&fake, TOKEN));
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command.spawn().expect("spawn symdesk mcp");
    let mut stdin = child.stdin.take().expect("stdin");
    let mut stdout = BufReader::new(child.stdout.take().expect("stdout"));
    let import = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {"name": "import_paperless", "arguments": {}}});
    writeln!(stdin, "{import}").expect("send import");
    // A second call is answered while the import runs; its answer is the probe.
    let probe = json!({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}});
    writeln!(stdin, "{probe}").expect("send probe");
    stdin.flush().expect("flush");
    let mut line = String::new();
    loop {
        line.clear();
        assert!(
            stdout.read_line(&mut line).expect("read") > 0,
            "server ended early"
        );
        if line.contains("\"id\":2") {
            break;
        }
    }
    // Close the reader. The next answer cannot be written.
    drop(stdout);
    writeln!(
        stdin,
        "{}",
        json!({"jsonrpc": "2.0", "id": 3, "method": "tools/list", "params": {}})
    )
    .expect("send second probe");
    stdin.flush().expect("flush");
    let started = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().expect("poll") {
            break status;
        }
        assert!(
            started.elapsed() < Duration::from_secs(20),
            "the process kept running after its stdout was closed"
        );
        std::thread::sleep(Duration::from_millis(50));
    };
    assert!(!status.success(), "{status:?}");
    let imported = marker_notes(&fixture).len();
    assert!(imported < 60, "the import ran to the end: {imported} notes");
    drop(stdin);
}

// ------------------------------------------------------- the omitted watches

#[test]
fn start_watch_is_not_served_and_is_refused_in_both_modes() {
    let fixture = Fixture::new("ingest-start-watch");
    let inbox = fixture.cwd().join("inbox");
    fs::create_dir_all(&inbox).expect("inbox");
    for allow_write in [true, false] {
        let mut session = fixture.session(allow_write, &[]);
        assert!(
            !names(&session.tools())
                .iter()
                .any(|name| name == "start_watch")
        );
        let frame = session.call("start_watch", json!({"directory": inbox.to_str().unwrap()}));
        assert_eq!(frame["error"]["code"], -32601, "{frame}");
        assert_eq!(frame["error"]["message"], "Unknown tool: start_watch");
        finish_clean(session);
    }
    // Nothing started watching: a file dropped into the directory stays put.
    fs::write(inbox.join("dropped.txt"), "x\n").expect("drop");
    assert!(inbox.join("dropped.txt").exists());
    assert_eq!(vault_notes(&fixture), Vec::new());
}

#[test]
fn stop_watch_is_not_served_and_is_refused_in_both_modes() {
    let fixture = Fixture::new("ingest-stop-watch");
    for allow_write in [true, false] {
        let mut session = fixture.session(allow_write, &[]);
        assert!(
            !names(&session.tools())
                .iter()
                .any(|name| name == "stop_watch")
        );
        let frame = session.call("stop_watch", json!({"directory": "/nowhere"}));
        assert_eq!(frame["error"]["code"], -32601, "{frame}");
        assert_eq!(frame["error"]["message"], "Unknown tool: stop_watch");
        finish_clean(session);
    }
}
