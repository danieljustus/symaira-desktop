//! P4-fix4 I-2: Desktop's directory rule for the memory database is Brain's own
//! rule, path for path.
//!
//! Brain's `Store::open` cleans the path Go-style before it walks the directory
//! (so `link/..` never visits `link`), and joins a relative path to the logical
//! `PWD` when that names the working directory. Desktop calls Brain's own
//! `check_database_directory` for this, and the differential below proves the
//! three answers agree for every case: Desktop's prediction (`status_at`),
//! Desktop's real selection (`select_detailed`) and Brain's `Store::open`.
//!
//! The relative-path and logical-`PWD` cases depend on the working directory
//! and the `PWD` variable of the process, which a test must not change in its
//! own process. Each case therefore runs this very test binary again as a
//! child with that working directory and environment (`path_rule_child`), and
//! the parent compares what the child reports.
#![cfg(all(unix, feature = "embedded-memory"))]

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

use serde_json::{Value, json};
use symdesk_core::compose::Resolver;
use symdesk_service::memory_port::{Mode, select_detailed, status_at};

/// The database path a child reports on; unset in the parent test run.
const CASE: &str = "SYMDESK_PATHRULE_CASE";

fn resolver(bin: &Path) -> Resolver {
    Resolver {
        home: bin.display().to_string(),
        symaira_bin: bin.display().to_string(),
        path: String::new(),
        cwd: bin.to_path_buf(),
        allow_relative_path: false,
    }
}

/// The child half: status, real selection and Brain's open on one path, in the
/// working directory and environment the parent chose. Does nothing unless the
/// parent asked.
#[test]
fn path_rule_child() {
    let Ok(path) = std::env::var(CASE) else {
        return;
    };
    let database = PathBuf::from(path);
    let bin = std::env::temp_dir().join("symdesk-pathrule-none");
    let status = status_at(Mode::Embedded, &resolver(&bin), Some(database.clone()));
    let real = select_detailed(Mode::Embedded, resolver(&bin), Some(database.clone()));
    let brain = symbrain_memory::Store::open(&database);
    let report = json!({
        "status_backend": status.backend,
        "status_error": status.embedded_error,
        "real_ok": real.selected.is_ok(),
        "real_error": real.embedded_error,
        "brain_ok": brain.is_ok(),
        "brain_error": brain.err().map(|error| error.to_string()),
    });
    println!("PATHRULE {report}");
}

fn scratch() -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("symdesk-pathrule-{}-{nanos}", std::process::id()));
    fs::create_dir_all(&dir).expect("scratch");
    dir
}

fn create_database(path: &Path) {
    fs::create_dir_all(path.parent().expect("parent")).expect("dir");
    drop(symbrain_memory::Store::open(path).expect("create store"));
}

/// Runs the child with `cwd`, an optional logical `PWD` and the path `database`
/// exactly as given, and returns its report.
fn run_child(cwd: &Path, pwd: Option<&Path>, database: &str) -> Value {
    let mut command = Command::new(std::env::current_exe().expect("test binary"));
    command
        .args([
            "--exact",
            "path_rule_child",
            "--nocapture",
            "--test-threads=1",
        ])
        .current_dir(cwd)
        .env(CASE, database)
        .stdin(Stdio::null());
    match pwd {
        Some(pwd) => command.env("PWD", pwd),
        None => command.env_remove("PWD"),
    };
    let output = command.output().expect("child");
    let stdout = String::from_utf8_lossy(&output.stdout);
    let line = stdout
        .lines()
        // The harness starts the line ("test path_rule_child ... ").
        .find_map(|line| line.split_once("PATHRULE ").map(|(_, report)| report))
        .unwrap_or_else(|| {
            panic!(
                "no report ({}): {stdout}{}",
                output.status,
                String::from_utf8_lossy(&output.stderr)
            )
        });
    serde_json::from_str(line).expect("report is JSON")
}

struct Case {
    name: &'static str,
    cwd: PathBuf,
    pwd: Option<PathBuf>,
    database: String,
    refused: bool,
}

#[test]
fn desktop_prediction_real_selection_and_brains_open_agree_on_every_path_shape() {
    let root = scratch();
    let real = root.join("real");
    create_database(&root.join("memory.db"));
    create_database(&real.join("memory.db"));
    create_database(&real.join("data").join("memory.db"));
    // Neither link is owned by root, so Brain's rule refuses a walk through it.
    std::os::unix::fs::symlink("real", root.join("link")).expect("link");
    std::os::unix::fs::symlink("real", root.join("cwdlink")).expect("cwdlink");
    let text = |path: &Path| path.display().to_string();
    let cases = [
        Case {
            name: "absolute link/.. is cleaned before the walk",
            cwd: root.clone(),
            pwd: None,
            database: format!("{}/link/../memory.db", text(&root)),
            refused: false,
        },
        Case {
            name: "absolute through the link",
            cwd: root.clone(),
            pwd: None,
            database: format!("{}/link/memory.db", text(&root)),
            refused: true,
        },
        Case {
            name: "relative in the working directory",
            cwd: real.clone(),
            pwd: None,
            database: "memory.db".to_owned(),
            refused: false,
        },
        Case {
            name: "relative parent",
            cwd: real.clone(),
            pwd: None,
            database: "../memory.db".to_owned(),
            refused: false,
        },
        Case {
            name: "relative link/..",
            cwd: root.clone(),
            pwd: None,
            database: "link/../memory.db".to_owned(),
            refused: false,
        },
        Case {
            name: "relative through the link",
            cwd: root.clone(),
            pwd: None,
            database: "link/memory.db".to_owned(),
            refused: true,
        },
        Case {
            name: "logical PWD names a symlinked working directory",
            cwd: root.join("cwdlink"),
            pwd: Some(root.join("cwdlink")),
            database: "data/memory.db".to_owned(),
            refused: true,
        },
        Case {
            name: "a PWD that is not the working directory is ignored",
            cwd: root.join("cwdlink"),
            pwd: Some(root.clone()),
            database: "data/memory.db".to_owned(),
            refused: false,
        },
        Case {
            name: "logical PWD and a relative parent",
            cwd: root.join("cwdlink"),
            pwd: Some(root.join("cwdlink")),
            database: "../memory.db".to_owned(),
            refused: false,
        },
    ];
    for case in &cases {
        let report = run_child(&case.cwd, case.pwd.as_deref(), &case.database);
        let name = case.name;
        let brain_ok = report["brain_ok"].as_bool().expect("brain_ok");
        assert_eq!(brain_ok, !case.refused, "{name}: Brain's open: {report}");
        assert_eq!(
            report["real_ok"].as_bool().expect("real_ok"),
            brain_ok,
            "{name}: real selection vs Brain: {report}"
        );
        assert_eq!(
            report["status_backend"] == "embedded",
            brain_ok,
            "{name}: prediction vs Brain: {report}"
        );
        if case.refused {
            // One text everywhere: the store's open prefix and Brain's own error.
            let expected = format!(
                "failed to open memory database {}: {}",
                case.database,
                report["brain_error"].as_str().expect("brain error")
            );
            assert_eq!(report["real_error"], expected.as_str(), "{name}");
            assert_eq!(report["status_error"], expected.as_str(), "{name}");
        } else {
            assert!(report["real_error"].is_null(), "{name}: {report}");
            assert!(report["status_error"].is_null(), "{name}: {report}");
        }
    }
    let _ = fs::remove_dir_all(&root);
}
