//! `symdesk memory status` through the real binary (plan P4): text and JSON
//! output for each state, the database it resolves, and that it never creates
//! anything. Runs in both feature configurations.
#[path = "../../test-support/process_env.rs"]
mod process_env;
use process_env::IsolatedEnvironment;
use symdesk_service::memory_port::EMBEDDED_COMPILED;

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output},
    time::{SystemTime, UNIX_EPOCH},
};

use serde_json::Value;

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
            "symdesk-memory-status-{name}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(root.join("bin")).expect("empty PATH dir");
        fs::create_dir_all(root.join("tmp")).expect("temp dir");
        Self { root }
    }

    /// The store the Brain CLI and gateway share under this XDG data root.
    fn database(&self) -> PathBuf {
        self.root.join("xdg-data/symbrain/memory/default.db")
    }

    fn run(&self, memory: Option<&str>, args: &[&str]) -> Output {
        self.run_with_tmp(memory, args, &self.root.join("tmp"))
    }

    /// `run` with `TMPDIR` pointing at `tmp`: where the status puts its private
    /// snapshot of an existing database.
    fn run_with_tmp(&self, memory: Option<&str>, args: &[&str], tmp: &Path) -> Output {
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
            .env("TMPDIR", tmp)
            .env("PATH", self.root.join("bin"));
        // `isolated_env` pins `process`; `None` is the product default.
        match memory {
            Some(value) => command.env("SYMDESK_MEMORY", value),
            None => command.env_remove("SYMDESK_MEMORY"),
        };
        command.args(args).output().expect("run symdesk")
    }

    fn json(&self, memory: Option<&str>) -> Value {
        let output = self.run(memory, &["memory", "status", "--json"]);
        assert_eq!(output.status.code(), Some(0), "{}", stderr(&output));
        assert!(output.stderr.is_empty(), "{}", stderr(&output));
        serde_json::from_slice(&output.stdout).expect("one JSON document")
    }

    fn with_tool(&self) {
        use std::os::unix::fs::PermissionsExt;
        let tool = self.root.join("bin/symmemory");
        fs::write(&tool, "#!/bin/sh\nexit 0\n").expect("tool");
        fs::set_permissions(&tool, fs::Permissions::from_mode(0o700)).expect("mode");
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

/// Creates the shared store by a first write, as Desktop does.
fn seed_store(sandbox: &Sandbox) {
    let vault = sandbox.root.join("vault");
    fs::create_dir_all(vault.join("meetings")).expect("vault");
    fs::write(
        vault.join("meetings/confirmed.md"),
        "---\ntype: meeting\ntitle: Planning\ncreated: \"2026-04-02T08:00:00Z\"\ntags: []\nmeeting_id: m-200\nstarted_at: \"2026-04-02T08:00:00Z\"\nsymmeet_source:\n  artifact_schema_version: 2\n  review_state: reviewed\n---\nPlanning transcript\n",
    )
    .expect("note");
    let output = sandbox.run(
        Some("embedded"),
        &[
            "meeting",
            "publish",
            "meetings/confirmed.md",
            "--fact",
            "Seed fact",
            "--vault",
            vault.to_str().expect("utf-8"),
        ],
    );
    assert!(
        output.status.success(),
        "{} {}",
        stdout(&output),
        stderr(&output)
    );
    assert!(sandbox.database().exists());
}

#[test]
fn without_brain_the_default_is_unavailable_with_exit_zero_and_creates_nothing() {
    let sandbox = Sandbox::new("nothing");
    let json = sandbox.json(None);
    assert_eq!(json["mode"], "auto");
    assert_eq!(json["backend"], "none");
    assert_eq!(json["available"], false);
    assert_eq!(json["reason"], "symmemory not found on PATH");
    assert_eq!(json["process_tool"], false);
    assert_eq!(json["embedded_compiled"], EMBEDDED_COMPILED);
    if EMBEDDED_COMPILED {
        assert_eq!(
            json["database_path"],
            sandbox.database().to_str().expect("utf-8")
        );
        assert_eq!(json["database_exists"], false);
        assert_eq!(json["schema_state"], "absent");
    } else {
        assert_eq!(json["database_path"], Value::Null);
        assert_eq!(json["schema_state"], "not_compiled");
    }
    assert!(
        !sandbox.root.join("xdg-data").exists(),
        "status must not create the database or its directories"
    );
}

#[test]
fn text_output_states_the_backend_and_the_reason() {
    let sandbox = Sandbox::new("text");
    let output = sandbox.run(None, &["memory", "status"]);
    assert_eq!(output.status.code(), Some(0), "{}", stderr(&output));
    let text = stdout(&output);
    assert!(text.starts_with("memory: unavailable\n"), "{text}");
    assert!(text.contains("mode: auto\n"), "{text}");
    assert!(text.contains("symmemory on PATH: no\n"), "{text}");
    assert!(
        text.contains("reason: symmemory not found on PATH\n"),
        "{text}"
    );
    if EMBEDDED_COMPILED {
        assert!(text.contains("embedded backend: built in\n"), "{text}");
        assert!(text.contains("(not created yet)\n"), "{text}");
        assert!(text.contains("schema: absent\n"), "{text}");
    } else {
        assert!(text.contains("embedded backend: not built in\n"), "{text}");
        assert!(
            text.contains("database: none (no embedded backend in this build)\n"),
            "{text}"
        );
    }
    // `--output json` and `--json` are the same document.
    let by_output = sandbox.run(None, &["memory", "status", "--output", "json"]);
    let by_flag = sandbox.run(None, &["--json", "memory", "status"]);
    assert_eq!(by_output.stdout, by_flag.stdout);
    assert!(!by_flag.stdout.is_empty());
}

#[test]
fn the_process_tool_is_the_fallback_when_there_is_no_database() {
    let sandbox = Sandbox::new("tool");
    sandbox.with_tool();
    let json = sandbox.json(None);
    assert_eq!(json["backend"], "process");
    assert_eq!(json["available"], true);
    assert_eq!(json["process_tool"], true);
    assert_eq!(json["reason"], Value::Null);
}

#[test]
fn an_existing_brain_database_makes_the_default_embedded() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("existing");
    seed_store(&sandbox);
    let before = fs::read(sandbox.database()).expect("bytes before");
    let json = sandbox.json(None);
    assert_eq!(json["backend"], "embedded");
    assert_eq!(json["available"], true);
    assert_eq!(json["database_exists"], true);
    assert_eq!(json["schema_state"], "current");
    assert_eq!(json["reason"], Value::Null);
    let text = stdout(&sandbox.run(None, &["memory", "status"]));
    assert!(text.starts_with("memory: available (embedded)\n"), "{text}");
    assert!(text.contains("(exists)\n"), "{text}");
    assert_eq!(
        fs::read(sandbox.database()).expect("bytes after"),
        before,
        "status only looks"
    );
}

/// Bytes, mode, mtime and the directory listing of the database folder: what the
/// write-free status must not change.
fn database_fingerprint(sandbox: &Sandbox) -> (Vec<u8>, u32, (i64, i64), Vec<String>) {
    use std::os::unix::fs::MetadataExt;
    let database = sandbox.database();
    let metadata = fs::metadata(&database).expect("stat");
    let mut names: Vec<String> = fs::read_dir(database.parent().expect("parent"))
        .expect("read_dir")
        .map(|entry| {
            entry
                .expect("entry")
                .file_name()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    names.sort();
    (
        fs::read(&database).expect("bytes"),
        metadata.mode(),
        (metadata.mtime(), metadata.mtime_nsec()),
        names,
    )
}

#[test]
fn an_older_database_is_predicted_to_migrate_and_status_does_not_migrate_it() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("older");
    seed_store(&sandbox);
    rusqlite::Connection::open(sandbox.database())
        .expect("open")
        .execute(
            "DELETE FROM schema_migrations WHERE version=(SELECT MAX(version) FROM schema_migrations)",
            [],
        )
        .expect("drop the last recorded migration");
    let before = database_fingerprint(&sandbox);
    let json = sandbox.json(None);
    assert_eq!(json["backend"], "embedded");
    assert_eq!(json["available"], true);
    assert_eq!(json["schema_state"], "older");
    assert_eq!(json["schema_action"], "migrate_on_first_use");
    assert_eq!(json["embedded_error"], Value::Null);
    let text = stdout(&sandbox.run(None, &["memory", "status"]));
    assert!(text.contains("schema: older\n"), "{text}");
    assert!(
        text.contains("schema action: migrate_on_first_use\n"),
        "{text}"
    );
    assert_eq!(
        database_fingerprint(&sandbox),
        before,
        "the real binary's status must not migrate, chmod or touch the database"
    );
}

#[test]
fn a_newer_database_is_reported_and_falls_back() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("newer");
    seed_store(&sandbox);
    rusqlite::Connection::open(sandbox.database())
        .expect("open")
        .execute(
            "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
            [],
        )
        .expect("newer migration");
    let json = sandbox.json(None);
    assert_eq!(json["schema_state"], "newer");
    assert_eq!(json["backend"], "none");
    assert!(
        json["embedded_error"]
            .as_str()
            .expect("error")
            .contains("newer symbrain")
    );
    sandbox.with_tool();
    let json = sandbox.json(None);
    assert_eq!(json["backend"], "process");
    assert_eq!(json["schema_state"], "newer");
}

#[test]
fn explicit_modes_are_reported_as_configured() {
    let sandbox = Sandbox::new("modes");
    let process = sandbox.json(Some("process"));
    assert_eq!(
        (process["mode"].as_str(), process["backend"].as_str()),
        (Some("process"), Some("none"))
    );
    let embedded = sandbox.json(Some("embedded"));
    assert_eq!(embedded["mode"], "embedded");
    if EMBEDDED_COMPILED {
        assert_eq!(
            embedded["backend"], "embedded",
            "created by the first write"
        );
        assert_eq!(embedded["available"], true);
    } else {
        assert_eq!(embedded["backend"], "none");
        assert!(
            embedded["reason"]
                .as_str()
                .expect("reason")
                .contains("embedded-memory")
        );
    }
    assert!(!sandbox.root.join("xdg-data").exists());
}

#[test]
fn an_invalid_selection_is_the_one_failure() {
    let sandbox = Sandbox::new("invalid");
    let output = sandbox.run(Some("Embedded"), &["memory", "status"]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("SYMDESK_MEMORY"),
        "{}",
        stderr(&output)
    );
    let json = sandbox.run(Some("nope"), &["memory", "status", "--json"]);
    assert_eq!(json.status.code(), Some(1));
    let document: Value = serde_json::from_slice(&json.stdout).expect("error document");
    assert!(
        document["error"]
            .as_str()
            .expect("error")
            .contains("SYMDESK_MEMORY")
    );
}

#[test]
fn usage_errors_and_help_follow_the_declared_text() {
    let sandbox = Sandbox::new("usage");
    let group = sandbox.run(None, &["memory"]);
    let by_flag = sandbox.run(None, &["memory", "--help"]);
    let by_help = sandbox.run(None, &["help", "memory"]);
    assert_eq!(group.status.code(), Some(0));
    assert_eq!(group.stdout, by_flag.stdout);
    assert_eq!(group.stdout, by_help.stdout);
    assert!(stdout(&group).contains("  status      Show the selected memory backend"));
    let status_flag = sandbox.run(None, &["memory", "status", "--help"]);
    let status_help = sandbox.run(None, &["help", "memory", "status"]);
    assert_eq!(status_flag.status.code(), Some(0));
    assert_eq!(status_flag.stdout, status_help.stdout);
    assert!(stdout(&status_flag).contains("symdesk memory status [flags]"));

    let unknown = sandbox.run(None, &["memory", "frobnicate"]);
    assert_eq!(unknown.status.code(), Some(1));
    assert!(
        stderr(&unknown).contains("unknown command \"frobnicate\" for \"symdesk memory\""),
        "{}",
        stderr(&unknown)
    );
    let extra = sandbox.run(None, &["memory", "status", "extra"]);
    assert_eq!(extra.status.code(), Some(1));
    let bad_flag = sandbox.run(None, &["memory", "status", "--nope"]);
    assert_eq!(bad_flag.status.code(), Some(1));
    assert!(stderr(&bad_flag).contains("unknown flag: --nope"));
    let bad_output = sandbox.run(None, &["memory", "status", "--output", "xml"]);
    assert_eq!(bad_output.status.code(), Some(1));
    assert!(stderr(&bad_output).contains("invalid --output value"));
}

#[test]
fn the_root_help_lists_memory_between_meeting_and_recipe() {
    let sandbox = Sandbox::new("root-help");
    let output = sandbox.run(None, &["--help"]);
    let text = stdout(&output);
    let lines: Vec<&str> = text.lines().collect();
    let at = lines
        .iter()
        .position(|line| line.starts_with("  memory "))
        .expect("memory is listed");
    assert!(lines[at - 1].starts_with("  meeting "), "{text}");
    assert!(lines[at + 1].starts_with("  recipe "), "{text}");
}

/// The status reads an existing database through a private copy under
/// `TMPDIR`: the JSON says so (`schema_check`), the copy is gone afterwards,
/// and the user's files are as they were (names, bytes).
#[test]
fn the_status_copy_lives_under_tmpdir_and_is_removed() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("tmpdir");
    seed_store(&sandbox);
    let before = database_fingerprint(&sandbox);
    let json = sandbox.json(None);
    assert_eq!(json["schema_state"], "current");
    assert_eq!(json["schema_check"], "read");
    assert_eq!(
        fs::read_dir(sandbox.root.join("tmp")).expect("tmp").count(),
        0,
        "the private copy is removed"
    );
    assert_eq!(database_fingerprint(&sandbox), before);
    // Without a database nothing was looked at.
    let empty = Sandbox::new("tmpdir-absent");
    assert_eq!(empty.json(None)["schema_check"], Value::Null);
}

/// `TMPDIR` is honoured: pointing it where no private directory can be made
/// gives the conservative `copy_unreadable`, naming that directory, with exit
/// 0 and the database untouched.
#[test]
fn an_unusable_tmpdir_is_a_conservative_unchecked_naming_it() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let sandbox = Sandbox::new("tmpdir-bad");
    seed_store(&sandbox);
    let before = database_fingerprint(&sandbox);
    let nowhere = sandbox.root.join("no-such-temp-dir");
    let output = sandbox.run_with_tmp(None, &["memory", "status", "--json"], &nowhere);
    assert_eq!(output.status.code(), Some(0), "{}", stderr(&output));
    let json: Value = serde_json::from_slice(&output.stdout).expect("one JSON document");
    assert_eq!(json["schema_state"], "unchecked");
    assert_eq!(json["schema_check"], "copy_unreadable");
    assert_eq!(json["schema_action"], "refuse");
    let error = json["embedded_error"].as_str().expect("reason");
    assert!(
        error.contains("no-such-temp-dir") && error.contains("may still open it"),
        "{error}"
    );
    assert!(!nowhere.exists(), "status creates no temp directory tree");
    assert_eq!(database_fingerprint(&sandbox), before);
    let text = stdout(&sandbox.run_with_tmp(None, &["memory", "status"], &nowhere));
    assert!(text.contains("schema: unchecked\n"), "{text}");
    assert!(text.contains("schema check: copy_unreadable\n"), "{text}");
}
