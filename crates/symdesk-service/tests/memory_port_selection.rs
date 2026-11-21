//! Selection matrix for `SYMDESK_MEMORY` (plan P3/P4, K1 design §7, §11): `process`,
//! `embedded` and `auto`, with the `embedded-memory` feature compiled in or out.
//! The file runs in both feature configurations; the embedded arms branch on
//! `EMBEDDED_COMPILED` so each configuration asserts its own contract.
//!
//! Selection takes the database path explicitly (`select_at`), so no test
//! mutates the process environment.
#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use symdesk_core::compose::Resolver;
use symdesk_service::memory_port::{
    EMBEDDED_COMPILED, Mode, PROCESS_UNAVAILABLE, Selected, parse_mode, select_at,
};

fn scratch(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-selection-{name}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// A resolver whose only search directory is `bin` (no PATH, no managed runtime).
fn resolver(bin: &Path) -> Resolver {
    Resolver {
        home: bin.display().to_string(),
        symaira_bin: bin.display().to_string(),
        path: String::new(),
        cwd: bin.to_path_buf(),
        allow_relative_path: false,
    }
}

/// An executable `symmemory` that answers the version probe.
fn with_tool(bin: &Path) {
    fs::create_dir_all(bin).expect("bin dir");
    let tool = bin.join("symmemory");
    fs::write(&tool, "#!/bin/sh\nexit 0\n").expect("tool");
    fs::set_permissions(&tool, fs::Permissions::from_mode(0o700)).expect("mode");
}

fn backend(selected: &Selected) -> String {
    match selected {
        Selected::Port(port) => port.backend().to_owned(),
        Selected::Unavailable(reason) => format!("unavailable: {reason}"),
    }
}

#[test]
fn the_environment_values_parse_to_the_three_modes() {
    // The default is `auto` since the P4 flip.
    assert_eq!(parse_mode(None), Ok(Mode::Auto));
    assert_eq!(parse_mode(Some("")), Ok(Mode::Auto));
    assert_eq!(parse_mode(Some("auto")), Ok(Mode::Auto));
    assert_eq!(parse_mode(Some("process")), Ok(Mode::Process));
    assert_eq!(parse_mode(Some("embedded")), Ok(Mode::Embedded));
    assert_eq!(parse_mode(Some(" auto ")), Ok(Mode::Auto));
    let error = parse_mode(Some("Embedded")).expect_err("case is significant");
    assert!(error.contains("SYMDESK_MEMORY"), "{error}");
    assert!(error.contains("process, embedded or auto"), "{error}");
}

#[test]
fn process_without_the_tool_is_unavailable_with_the_frozen_text() {
    let root = scratch("process-missing");
    let selected = select_at(
        Mode::Process,
        resolver(&root.join("empty")),
        Some(root.join("memory.db")),
    )
    .expect("select");
    assert_eq!(
        backend(&selected),
        format!("unavailable: {PROCESS_UNAVAILABLE}")
    );
    assert!(
        !root.join("memory.db").exists(),
        "process selection must not open the database"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn process_with_the_tool_selects_the_process_port() {
    let root = scratch("process-present");
    with_tool(&root.join("bin"));
    let selected = select_at(Mode::Process, resolver(&root.join("bin")), None).expect("select");
    assert_eq!(backend(&selected), "process");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn embedded_with_the_feature_compiled_out_names_the_feature() {
    if EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("embedded-off");
    let error = match select_at(
        Mode::Embedded,
        resolver(&root.join("bin")),
        Some(root.join("memory.db")),
    ) {
        Err(error) => error,
        Ok(selected) => panic!("embedded must not fall back: {}", backend(&selected)),
    };
    assert!(error.contains("embedded-memory"), "{error}");
    assert!(
        !root.join("memory.db").exists(),
        "a refused selection must not create the database"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_with_the_feature_compiled_out_is_process() {
    if EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-off");
    with_tool(&root.join("bin"));
    let present = select_at(Mode::Auto, resolver(&root.join("bin")), None).expect("select");
    assert_eq!(backend(&present), "process");
    let missing = select_at(Mode::Auto, resolver(&root.join("none")), None).expect("select");
    assert_eq!(
        backend(&missing),
        format!("unavailable: {PROCESS_UNAVAILABLE}")
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn embedded_with_the_feature_selects_the_port_without_creating_the_database() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("embedded-on");
    let database = root.join("data").join("memory.db");
    // No tool on the resolver: embedded must not depend on the sibling binary.
    let selected = select_at(
        Mode::Embedded,
        resolver(&root.join("none")),
        Some(database.clone()),
    )
    .expect("select");
    assert_eq!(backend(&selected), "embedded");
    assert!(
        !database.exists(),
        "selection must not create the database; the first write does"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_with_the_feature_and_no_database_uses_process_and_creates_nothing() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-no-database");
    with_tool(&root.join("bin"));
    let database = root.join("data").join("memory.db");
    let selected = select_at(
        Mode::Auto,
        resolver(&root.join("bin")),
        Some(database.clone()),
    )
    .expect("select");
    assert_eq!(backend(&selected), "process");
    assert!(
        !database.exists() && !root.join("data").exists(),
        "auto never creates a database"
    );
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_with_the_feature_and_no_database_or_tool_is_unavailable_and_creates_nothing() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-nothing");
    let database = root.join("data").join("memory.db");
    let selected = select_at(
        Mode::Auto,
        resolver(&root.join("none")),
        Some(database.clone()),
    )
    .expect("select");
    assert_eq!(
        backend(&selected),
        format!("unavailable: {PROCESS_UNAVAILABLE}"),
        "the frozen unavailable text, without the embedded reason"
    );
    assert!(!database.exists(), "auto never creates a database");
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn auto_with_the_feature_uses_an_existing_database_even_when_the_tool_exists() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-on");
    with_tool(&root.join("bin"));
    let database = root.join("memory.db");
    drop(symdesk_service::memory_store::open(&database).expect("existing database"));
    let selected = select_at(
        Mode::Auto,
        resolver(&root.join("bin")),
        Some(database.clone()),
    )
    .expect("select");
    assert_eq!(backend(&selected), "embedded");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_falls_back_to_process_when_the_database_cannot_be_opened() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-fallback");
    let database = newer_database(&root);
    with_tool(&root.join("bin"));
    let selected = select_at(
        Mode::Auto,
        resolver(&root.join("bin")),
        Some(database.clone()),
    )
    .expect("auto never fails where process would succeed");
    assert_eq!(backend(&selected), "process");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_with_a_refused_database_and_no_tool_is_unavailable_with_the_reason() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("auto-unavailable");
    let database = newer_database(&root);
    let selected = select_at(Mode::Auto, resolver(&root.join("none")), Some(database))
        .expect("auto degrades to unavailable, it does not fail");
    let reason = match selected {
        Selected::Unavailable(reason) => reason,
        Selected::Port(port) => panic!("expected unavailable, got {}", port.backend()),
    };
    assert!(reason.starts_with(PROCESS_UNAVAILABLE), "{reason}");
    assert!(reason.contains("newer"), "{reason}");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn embedded_refuses_a_database_written_by_a_newer_schema() {
    if !EMBEDDED_COMPILED {
        return;
    }
    let root = scratch("embedded-newer");
    let database = newer_database(&root);
    let before = fs::read(&database).expect("read before");
    let error = match select_at(
        Mode::Embedded,
        resolver(&root.join("bin")),
        Some(database.clone()),
    ) {
        Err(error) => error,
        Ok(selected) => panic!("embedded must refuse: {}", backend(&selected)),
    };
    assert!(error.contains("newer symbrain"), "{error}");
    assert!(error.contains("035_future_schema"), "{error}");
    assert!(error.contains("SYMDESK_MEMORY=process"), "{error}");
    let after = fs::read(&database).expect("read after");
    assert_eq!(before, after, "a refused database must not be modified");
    let _ = fs::remove_dir_all(&root);
}

/// Creates a store at the current schema, then records a migration this
/// build does not know, as a newer Brain would.
#[cfg(feature = "embedded-memory")]
fn newer_database(root: &Path) -> PathBuf {
    let database = root.join("newer").join("memory.db");
    {
        let store = symdesk_service::memory_store::open(&database).expect("current store");
        drop(store);
    }
    let connection = rusqlite::Connection::open(&database).expect("open for seeding");
    connection
        .execute(
            "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
            [],
        )
        .expect("seed newer migration");
    database
}

#[cfg(not(feature = "embedded-memory"))]
fn newer_database(root: &Path) -> PathBuf {
    // Without the feature there is no store to refuse; a file is enough to
    // keep the tests' shape identical. Those arms return early.
    let database = root.join("newer").join("memory.db");
    fs::create_dir_all(database.parent().expect("parent")).expect("dir");
    fs::write(&database, b"").expect("file");
    database
}

/// Restores a directory's mode on drop, so a failing assertion cannot leave an
/// unreadable scratch directory behind.
#[cfg(feature = "embedded-memory")]
struct RestoreMode {
    path: PathBuf,
}

#[cfg(feature = "embedded-memory")]
impl RestoreMode {
    /// Removes all access to `path`. `None` when the process is not subject to
    /// permissions (root), where the scenario cannot be produced.
    fn deny(path: &Path, probe: &Path) -> Option<Self> {
        let guard = Self {
            path: path.to_path_buf(),
        };
        fs::set_permissions(path, fs::Permissions::from_mode(0o000)).expect("chmod 000");
        if fs::metadata(probe).is_ok() {
            return None;
        }
        Some(guard)
    }
}

#[cfg(feature = "embedded-memory")]
impl Drop for RestoreMode {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.path, fs::Permissions::from_mode(0o755));
    }
}

/// A database that exists under a parent directory the process cannot search.
/// `None` when permissions do not apply (root).
#[cfg(feature = "embedded-memory")]
fn unreadable_database(root: &Path) -> Option<(PathBuf, RestoreMode)> {
    let data = root.join("data");
    let database = data.join("memory.db");
    drop(symdesk_service::memory_store::open(&database).expect("seed"));
    let restore = RestoreMode::deny(&data, &database)?;
    Some((database, restore))
}

#[cfg(feature = "embedded-memory")]
#[test]
fn embedded_fails_when_the_database_cannot_be_inspected() {
    let root = scratch("embedded-unreadable");
    let Some((database, restore)) = unreadable_database(&root) else {
        return;
    };
    let error = match select_at(Mode::Embedded, resolver(&root.join("none")), Some(database)) {
        Err(error) => error,
        Ok(selected) => panic!("embedded must fail: {}", backend(&selected)),
    };
    assert!(
        error.contains("failed to inspect memory database"),
        "{error}"
    );
    drop(restore);
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn auto_keeps_the_reason_when_the_database_cannot_be_inspected() {
    let root = scratch("auto-unreadable");
    let Some((database, restore)) = unreadable_database(&root) else {
        return;
    };
    // No tool: unavailable, with both the frozen text and the embedded reason.
    let selected = select_at(
        Mode::Auto,
        resolver(&root.join("none")),
        Some(database.clone()),
    )
    .expect("auto degrades, it does not fail");
    let reason = match selected {
        Selected::Unavailable(reason) => reason,
        Selected::Port(port) => panic!("expected unavailable, got {}", port.backend()),
    };
    assert!(reason.starts_with(PROCESS_UNAVAILABLE), "{reason}");
    assert!(reason.contains("embedded memory unavailable"), "{reason}");
    assert!(
        reason.contains("failed to inspect memory database"),
        "{reason}"
    );
    // With a tool: the process backend.
    with_tool(&root.join("bin"));
    let selected = select_at(Mode::Auto, resolver(&root.join("bin")), Some(database))
        .expect("auto falls back");
    assert_eq!(backend(&selected), "process");
    drop(restore);
    let _ = fs::remove_dir_all(&root);
}
