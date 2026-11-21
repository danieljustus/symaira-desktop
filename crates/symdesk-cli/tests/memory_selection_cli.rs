//! `SYMDESK_MEMORY` through the real `symdesk` binary (plans P3 and P4): the
//! default is `auto` (an existing Brain store, else `symmemory`, else memory
//! unavailable), embedded opens the shared store lazily, a bad value is a clear
//! error, and `auto` never fails where process would succeed.
//!
//! Every process runs with an isolated environment: a temp HOME and XDG roots,
//! and a PATH that holds no `symmemory`.
#[path = "../../test-support/process_env.rs"]
mod process_env;
use process_env::IsolatedEnvironment;
use symdesk_service::memory_port::EMBEDDED_COMPILED;

use std::{
    fs,
    path::PathBuf,
    process::{Command, Output},
    time::{SystemTime, UNIX_EPOCH},
};

const NOTE: &str = "meetings/confirmed.md";
const NOTE_BODY: &str = "---\ntype: meeting\ntitle: Planning\ncreated: \"2026-04-02T08:00:00Z\"\ntags: []\nmeeting_id: m-200\nstarted_at: \"2026-04-02T08:00:00Z\"\nsymmeet_source:\n  artifact_schema_version: 2\n  review_state: reviewed\n---\nPlanning transcript\n";

struct Sandbox {
    root: PathBuf,
}

impl Sandbox {
    fn new(name: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .expect("clock")
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "symdesk-memory-cli-{name}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(root.join("vault/meetings")).expect("vault");
        fs::create_dir_all(root.join("bin")).expect("empty PATH dir");
        fs::write(root.join("vault").join(NOTE), NOTE_BODY).expect("note");
        Self { root }
    }

    fn vault(&self) -> PathBuf {
        self.root.join("vault")
    }

    fn xdg_data(&self) -> PathBuf {
        self.root.join("xdg-data")
    }

    /// The store the Brain CLI and gateway share under this XDG data root.
    fn database(&self) -> PathBuf {
        self.xdg_data().join("symbrain/memory/default.db")
    }

    fn command(&self, memory: Option<&str>) -> Command {
        let mut command = Command::new(env!("CARGO_BIN_EXE_symdesk"));
        command
            .current_dir(self.vault())
            .isolated_env()
            .env("HOME", self.root.join("home"))
            .env("USERPROFILE", self.root.join("home"))
            .env("XDG_CONFIG_HOME", self.root.join("config"))
            .env("XDG_DATA_HOME", self.xdg_data())
            .env("XDG_CACHE_HOME", self.root.join("cache"))
            .env("TZ", "UTC")
            .env("LANG", "C")
            .env("LC_ALL", "C")
            .env("PATH", self.root.join("bin"));
        // `isolated_env` pins `process`; `None` here means the variable is unset,
        // that is, the product default.
        match memory {
            Some(value) => command.env("SYMDESK_MEMORY", value),
            None => command.env_remove("SYMDESK_MEMORY"),
        };
        command
    }

    /// `symdesk <args> --vault <vault>` under the given memory selection.
    fn run(&self, memory: Option<&str>, args: &[&str]) -> Output {
        let vault = self.vault();
        let mut all: Vec<&str> = args.to_vec();
        all.push("--vault");
        all.push(vault.to_str().expect("utf-8 vault"));
        self.command(memory)
            .args(all)
            .output()
            .expect("run symdesk")
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn text(output: &Output) -> (String, String) {
    (
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

#[test]
fn commands_that_do_not_touch_memory_never_create_the_store() {
    let sandbox = Sandbox::new("lazy");
    for memory in [None, Some("embedded"), Some("auto")] {
        let output = sandbox
            .command(memory)
            .arg("version")
            .output()
            .expect("run symdesk");
        assert!(output.status.success(), "{:?}: {:?}", memory, text(&output));
    }
    assert!(
        !sandbox.database().exists(),
        "version must not open the memory store"
    );
    let _ = fs::remove_dir_all(sandbox.root.join("xdg-data"));
}

#[test]
fn an_unknown_selection_is_a_clear_error_naming_the_variable() {
    let sandbox = Sandbox::new("bad-value");
    let output = sandbox.run(Some("Embedded"), &["related", NOTE]);
    let (_, stderr) = text(&output);
    assert!(!output.status.success());
    assert!(stderr.contains("SYMDESK_MEMORY"), "{stderr}");
    assert!(stderr.contains("process, embedded or auto"), "{stderr}");
}

#[test]
fn the_default_selection_answers_related_without_a_store() {
    let sandbox = Sandbox::new("default");
    let output = sandbox.run(None, &["related", NOTE, "--json"]);
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
    assert!(!sandbox.database().exists(), "auto never creates a store");
}

/// Desktop without Brain keeps working: no store and no `symmemory` is "memory
/// unavailable" (the frozen text), never a crash, and nothing is created.
#[test]
fn the_default_without_brain_reports_memory_unavailable_and_creates_nothing() {
    let sandbox = Sandbox::new("default-no-brain");
    let output = sandbox.run(None, &["meeting", "publish", NOTE, "--fact", "A fact"]);
    let (stdout, stderr) = text(&output);
    assert!(!output.status.success(), "{stdout}");
    assert!(stderr.contains("symmemory not found on PATH"), "{stderr}");
    assert!(!sandbox.database().exists(), "auto never creates a store");
    let related = sandbox.run(None, &["related", NOTE, "--json"]);
    assert!(related.status.success(), "{:?}", text(&related));
}

/// The flip itself: with a Brain store present and no `symmemory`, an unset
/// `SYMDESK_MEMORY` uses the embedded store.
#[test]
fn the_default_uses_an_existing_brain_store() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("default-existing");
    seed_store(&sandbox);
    let output = sandbox.run(None, &["meeting", "publish", NOTE, "--fact", "Second fact"]);
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
    let connection = rusqlite::Connection::open(sandbox.database()).expect("inspect store");
    let stored: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM memories WHERE content='Second fact'",
            [],
            |row| row.get(0),
        )
        .expect("count");
    assert_eq!(stored, 1, "the default wrote through the embedded store");
}

#[test]
fn embedded_without_the_feature_names_the_feature_and_creates_nothing() {
    if EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("feature-off");
    let output = sandbox.run(Some("embedded"), &["related", NOTE]);
    let (_, stderr) = text(&output);
    assert!(!output.status.success());
    assert!(stderr.contains("embedded-memory"), "{stderr}");
    assert!(!sandbox.database().exists());
}

#[test]
fn embedded_related_on_a_missing_store_answers_empty_and_creates_nothing() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("related-embedded");
    let output = sandbox.run(Some("embedded"), &["related", NOTE, "--json"]);
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
    assert!(
        !sandbox.database().exists(),
        "a read must not create the store"
    );
}

#[test]
fn embedded_related_answers_from_an_existing_store() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("related-existing");
    seed_store(&sandbox);
    let output = sandbox.run(Some("embedded"), &["related", NOTE, "--json"]);
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
    assert!(
        sandbox.database().exists(),
        "the seeded store is still there"
    );
}

/// Creates the shared store the way Desktop does: by a first write.
fn seed_store(sandbox: &Sandbox) {
    let output = sandbox.run(
        Some("embedded"),
        &["meeting", "publish", NOTE, "--fact", "Seed fact"],
    );
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "seed: {stdout} {stderr}");
    assert!(
        sandbox.database().exists(),
        "the first write creates the store"
    );
}

#[test]
fn embedded_publish_writes_provenance_and_records_the_ledger_on_the_note() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("publish");
    let fact = "Launch moved to May";
    let output = sandbox.run(
        Some("embedded"),
        &["meeting", "publish", NOTE, "--fact", fact],
    );
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
    assert!(stdout.contains("FactsPublished:["), "{stdout}");
    assert!(!stdout.contains("FactsPublished:[]"), "{stdout}");

    let connection = rusqlite::Connection::open(sandbox.database()).expect("inspect store");
    let (source, source_ref, fact_hash): (String, String, Option<String>) = connection
        .query_row(
            "SELECT json_extract(metadata,'$.source'), json_extract(metadata,'$.source_ref'), json_extract(metadata,'$.fact_sha256') FROM memories WHERE content=?1",
            [fact],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )
        .expect("the fact is stored");
    assert_eq!(source, "symdesk");
    assert_eq!(source_ref, NOTE);
    assert_eq!(
        fact_hash, None,
        "the store keeps no hash of the fact; the note ledger is the only one"
    );
}

#[test]
fn embedded_refuses_a_newer_schema_with_a_clear_message_and_leaves_it_alone() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("newer");
    seed_store(&sandbox);
    {
        let connection = rusqlite::Connection::open(sandbox.database()).expect("open");
        connection
            .execute(
                "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
                [],
            )
            .expect("newer migration");
    }
    let before = fs::read(sandbox.database()).expect("bytes before");

    let output = sandbox.run(Some("embedded"), &["related", NOTE]);
    let (_, stderr) = text(&output);
    assert!(!output.status.success());
    assert!(stderr.contains("newer symbrain"), "{stderr}");
    assert!(stderr.contains("SYMDESK_MEMORY=process"), "{stderr}");
    let connection = rusqlite::Connection::open(sandbox.database()).expect("reopen");
    let versions: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM schema_migrations WHERE version='035_future_schema'",
            [],
            |row| row.get(0),
        )
        .expect("count");
    assert_eq!(
        versions, 1,
        "the refused store keeps its newer migration row"
    );
    drop(connection);
    assert_eq!(
        before.len(),
        fs::read(sandbox.database()).expect("after").len()
    );
}

#[test]
fn auto_falls_back_to_process_where_the_store_is_refused_and_never_fails() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("auto-fallback");
    seed_store(&sandbox);
    {
        let connection = rusqlite::Connection::open(sandbox.database()).expect("open");
        connection
            .execute(
                "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
                [],
            )
            .expect("newer migration");
    }

    // No symmemory on PATH: process would answer "no memory", so auto must too.
    let output = sandbox.run(Some("auto"), &["related", NOTE, "--json"]);
    let (stdout, stderr) = text(&output);
    assert!(output.status.success(), "{stdout} {stderr}");
}
