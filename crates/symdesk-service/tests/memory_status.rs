//! `memory_port::status_at` (plan P4): what `symdesk memory status` reports for
//! every selection state, and that the report agrees with `select_at`.
//!
//! The matrix is the `auto` fallback order: embedded database present, else the
//! `symmemory` process when installed, else unavailable. Runs in both feature
//! configurations; the embedded arms branch on `EMBEDDED_COMPILED`. Nothing
//! mutates the process environment: the database path is passed explicitly.
#![cfg(unix)]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use symdesk_core::compose::Resolver;
use symdesk_service::memory_port::{
    EMBEDDED_COMPILED, MemoryStatus, Mode, PROCESS_UNAVAILABLE, Selected, select_at, status_at,
};

fn scratch(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-status-{name}-{}-{nanos}",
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

fn with_tool(bin: &Path) {
    fs::create_dir_all(bin).expect("bin dir");
    let tool = bin.join("symmemory");
    fs::write(&tool, "#!/bin/sh\nexit 0\n").expect("tool");
    fs::set_permissions(&tool, fs::Permissions::from_mode(0o700)).expect("mode");
}

/// What status must leave alone. The raw bytes of a WAL database change when a
/// connection elsewhere in the process checkpoints, so a store is compared by
/// its recorded migrations; a file that is not a database by its bytes.
type Snapshot = (bool, Option<Vec<String>>, Option<Vec<u8>>);

#[cfg(feature = "embedded-memory")]
fn snapshot(path: &Path) -> Snapshot {
    let migrations =
        rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .and_then(|connection| {
                let mut statement =
                    connection.prepare("SELECT version FROM schema_migrations ORDER BY version")?;
                statement
                    .query_map([], |row| row.get::<_, String>(0))?
                    .collect()
            })
            .ok();
    let bytes = if migrations.is_none() {
        fs::read(path).ok()
    } else {
        None
    };
    (path.exists(), migrations, bytes)
}

#[cfg(not(feature = "embedded-memory"))]
fn snapshot(path: &Path) -> Snapshot {
    (path.exists(), None, fs::read(path).ok())
}

fn selected_backend(selected: &Selected) -> &'static str {
    match selected {
        Selected::Port(port) => port.backend(),
        Selected::Unavailable(_) => "none",
    }
}

/// The status, checked against what `select_at` does on the same inputs. The
/// status runs first and must leave the database file as it found it.
fn status_and_select(mode: Mode, bin: &Path, database: &Path) -> MemoryStatus {
    let before = snapshot(database);
    let status = status_at(mode, &resolver(bin), Some(database.to_path_buf()));
    assert_eq!(
        snapshot(database),
        before,
        "status must not create, migrate or modify the database"
    );
    match select_at(mode, resolver(bin), Some(database.to_path_buf())) {
        Ok(selected) => {
            assert_eq!(status.backend, selected_backend(&selected), "{status:?}");
            assert_eq!(status.available, matches!(selected, Selected::Port(_)));
            if let Selected::Unavailable(reason) = selected {
                assert_eq!(status.reason.as_deref(), Some(reason.as_str()));
            }
        }
        Err(error) => {
            // `embedded` that cannot be used fails the command; status shows
            // the same text as the reason.
            assert_eq!(status.backend, "none", "{status:?}");
            assert_eq!(status.reason.as_deref(), Some(error.as_str()));
        }
    }
    status
}

#[cfg(feature = "embedded-memory")]
fn create_database(path: &Path) {
    drop(symdesk_service::memory_store::open(path).expect("create store"));
}

#[cfg(feature = "embedded-memory")]
fn record_future_migration(path: &Path) {
    rusqlite::Connection::open(path)
        .expect("open for seeding")
        .execute(
            "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
            [],
        )
        .expect("seed newer migration");
}

#[test]
fn the_report_names_its_fields_in_snake_case() {
    let root = scratch("json");
    let status = status_at(
        Mode::Auto,
        &resolver(&root.join("none")),
        Some(root.join("memory.db")),
    );
    let value = serde_json::to_value(&status).expect("serialize");
    let mut keys: Vec<&str> = value
        .as_object()
        .expect("object")
        .keys()
        .map(String::as_str)
        .collect();
    keys.sort_unstable();
    assert_eq!(
        keys,
        [
            "available",
            "backend",
            "database_exists",
            "database_path",
            "embedded_compiled",
            "embedded_error",
            "mode",
            "process_tool",
            "reason",
            "schema_state"
        ]
    );
    assert_eq!(value["mode"], "auto");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn process_mode_reports_the_tool_and_never_touches_the_database() {
    let root = scratch("process");
    let database = root.join("data").join("memory.db");
    let missing = status_and_select(Mode::Process, &root.join("none"), &database);
    assert_eq!((missing.backend, missing.available), ("none", false));
    assert_eq!(missing.reason.as_deref(), Some(PROCESS_UNAVAILABLE));
    assert!(!missing.process_tool);
    with_tool(&root.join("bin"));
    let present = status_and_select(Mode::Process, &root.join("bin"), &database);
    assert_eq!((present.backend, present.available), ("process", true));
    assert!(present.process_tool && present.reason.is_none());
    assert!(!root.join("data").exists(), "nothing is created");
    let _ = fs::remove_dir_all(&root);
}

#[test]
fn auto_without_a_database_uses_the_process_tool_else_is_unavailable() {
    let root = scratch("auto-absent");
    let database = root.join("data").join("memory.db");
    // No database, no tool: unavailable with the frozen text; not an error.
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((none.backend, none.available), ("none", false));
    assert_eq!(none.reason.as_deref(), Some(PROCESS_UNAVAILABLE));
    assert!(none.embedded_error.is_none());
    // No database, tool installed: process.
    with_tool(&root.join("bin"));
    let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!((process.backend, process.available), ("process", true));
    assert!(process.reason.is_none());
    if EMBEDDED_COMPILED {
        assert_eq!(process.database_exists, Some(false));
        assert_eq!(process.schema_state, "absent");
        assert_eq!(
            process.database_path.as_deref(),
            Some(database.to_str().expect("utf-8"))
        );
    } else {
        assert_eq!(process.database_exists, None);
        assert_eq!(process.schema_state, "not_compiled");
        assert_eq!(process.database_path, None);
    }
    assert!(
        !root.join("data").exists(),
        "status never creates a database"
    );
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn auto_with_an_existing_database_is_embedded_with_or_without_the_tool() {
    let root = scratch("auto-present");
    let database = root.join("memory.db");
    create_database(&database);
    let alone = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((alone.backend, alone.available), ("embedded", true));
    assert_eq!(alone.database_exists, Some(true));
    assert_eq!(alone.schema_state, "current");
    assert!(alone.reason.is_none() && alone.embedded_error.is_none());
    assert!(!alone.process_tool);
    with_tool(&root.join("bin"));
    let both = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(both.backend, "embedded", "the existing database wins");
    assert!(both.process_tool);
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn an_older_database_is_reported_without_being_migrated() {
    let root = scratch("older");
    let database = root.join("memory.db");
    create_database(&database);
    rusqlite::Connection::open(&database)
        .expect("open")
        .execute(
            "DELETE FROM schema_migrations WHERE version=(SELECT MAX(version) FROM schema_migrations)",
            [],
        )
        .expect("drop the last recorded migration");
    let status = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(status.schema_state, "older");
    assert_eq!(status.backend, "embedded", "opening migrates it forward");
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_newer_database_falls_back_with_its_reason_and_stays_untouched() {
    let root = scratch("newer");
    let database = root.join("memory.db");
    create_database(&database);
    record_future_migration(&database);
    // No tool: unavailable, naming both the frozen text and the refusal.
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((none.backend, none.available), ("none", false));
    assert_eq!(none.schema_state, "newer");
    let reason = none.reason.expect("reason");
    assert!(reason.starts_with(PROCESS_UNAVAILABLE), "{reason}");
    assert!(reason.contains("035_future_schema"), "{reason}");
    assert!(
        none.embedded_error
            .expect("error")
            .contains("newer symbrain")
    );
    // Tool installed: process, and the refusal stays visible.
    with_tool(&root.join("bin"));
    let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(process.backend, "process");
    assert!(process.reason.is_none());
    assert!(
        process
            .embedded_error
            .expect("error")
            .contains("newer symbrain")
    );
    // Explicit embedded refuses.
    let embedded = status_and_select(Mode::Embedded, &root.join("bin"), &database);
    assert_eq!((embedded.backend, embedded.available), ("none", false));
    assert!(embedded.reason.expect("reason").contains("newer symbrain"));
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_file_that_is_not_a_database_is_unreadable() {
    let root = scratch("garbage");
    let database = root.join("memory.db");
    fs::write(&database, b"this is not an sqlite database, not even close").expect("garbage");
    let status = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(status.schema_state, "unreadable");
    assert_eq!(status.database_exists, Some(true));
    assert_eq!(status.backend, "none");
    assert!(
        status
            .embedded_error
            .expect("error")
            .contains("failed to inspect memory database")
    );
    let _ = fs::remove_dir_all(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn embedded_mode_without_a_database_is_available_and_creates_nothing() {
    let root = scratch("embedded-absent");
    let database = root.join("data").join("memory.db");
    let status = status_and_select(Mode::Embedded, &root.join("none"), &database);
    assert_eq!((status.backend, status.available), ("embedded", true));
    assert_eq!(status.database_exists, Some(false));
    assert!(status.reason.is_none());
    assert!(!root.join("data").exists(), "the first write creates it");
    let _ = fs::remove_dir_all(&root);
}

/// RR-1: a metadata failure on the database path is an embedded failure with
/// its reason, never an absent database (and never a created one).
#[cfg(feature = "embedded-memory")]
#[test]
fn a_metadata_error_is_reported_as_unchecked_not_as_absent() {
    let root = scratch("metadata");
    let data = root.join("data");
    let database = data.join("memory.db");
    create_database(&database);
    fs::set_permissions(&data, fs::Permissions::from_mode(0o000)).expect("chmod 000");
    let restore = scopeguard(&data);
    if fs::metadata(&database).is_ok() {
        // Running as root: permissions do not apply, the case cannot occur.
        drop(restore);
        let _ = fs::remove_dir_all(&root);
        return;
    }
    // Auto, no tool: unavailable with both texts.
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(none.database_exists, None, "unknown, not false");
    assert_eq!(none.schema_state, "unchecked");
    assert_eq!(none.backend, "none");
    let reason = none.reason.expect("reason");
    assert!(reason.starts_with(PROCESS_UNAVAILABLE), "{reason}");
    assert!(reason.contains("embedded memory unavailable"), "{reason}");
    assert!(
        none.embedded_error
            .expect("error")
            .contains("failed to inspect")
    );
    // Auto with a tool: process.
    with_tool(&root.join("bin"));
    let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(process.backend, "process");
    assert_eq!(process.database_exists, None);
    // Explicit embedded: failure, same text as `select_at`.
    let embedded = status_and_select(Mode::Embedded, &root.join("bin"), &database);
    assert_eq!(embedded.backend, "none");
    assert!(
        embedded
            .reason
            .expect("reason")
            .contains("failed to inspect memory database")
    );
    drop(restore);
    let _ = fs::remove_dir_all(&root);
}

/// Restores a directory's mode on drop so a failing assertion cannot leave an
/// unreadable scratch directory behind.
#[cfg(feature = "embedded-memory")]
struct RestoreMode(PathBuf);

#[cfg(feature = "embedded-memory")]
fn scopeguard(path: &Path) -> RestoreMode {
    RestoreMode(path.to_path_buf())
}

#[cfg(feature = "embedded-memory")]
impl Drop for RestoreMode {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
    }
}

#[cfg(not(feature = "embedded-memory"))]
#[test]
fn without_the_feature_embedded_is_unavailable_naming_the_feature() {
    let root = scratch("not-compiled");
    let database = root.join("memory.db");
    let status = status_and_select(Mode::Embedded, &root.join("none"), &database);
    assert!(!status.embedded_compiled);
    assert_eq!((status.backend, status.available), ("none", false));
    assert!(status.reason.expect("reason").contains("embedded-memory"));
    assert!(!database.exists());
    let _ = fs::remove_dir_all(&root);
}
