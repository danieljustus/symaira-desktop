//! `memory_port::status_at` (plan P4): what `symdesk memory status` reports for
//! every selection state, that it is write-free, and that its prediction is
//! what the next memory command then does.
//!
//! Status predicts: it runs the selection routine the commands run, without
//! the final open, and asks the same side-effect-free `plan_open` for every
//! precondition of that open (P4 review I-1, coordinator decision on data
//! safety: the app calls it whenever Discover opens). Two proofs back that up
//! for every fixture state below:
//!
//! * write-free: a fingerprint of the whole fixture tree (names, kinds, modes,
//!   mtimes, sizes and content hashes, including the directory itself) is equal
//!   before and after `status_at`;
//! * agreement: the same inputs run through the real selection (`select_detailed`,
//!   which performs the open) on a copy of the fixture pick the same backend with
//!   the same reason and embedded error, and the copy changes exactly as
//!   `schema_action` says (migrated, or untouched). Brain's own `Store::open` is
//!   run on a second copy as an oracle for the precondition predicate, so a
//!   predicate that refuses what Brain would open (or the reverse) fails here.
//!
//! The matrix is the `auto` fallback order: embedded database present, else the
//! `symmemory` process when installed, else unavailable. Runs in both feature
//! configurations; the embedded arms branch on `EMBEDDED_COMPILED`. Nothing
//! mutates the process environment: the database path is passed explicitly.
#![cfg(unix)]

use std::{
    collections::hash_map::DefaultHasher,
    fs,
    hash::{Hash, Hasher},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::atomic::{AtomicUsize, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

use symdesk_core::compose::Resolver;
use symdesk_service::memory_port::{
    EMBEDDED_COMPILED, MemoryStatus, Mode, PROCESS_UNAVAILABLE, Selected, select_detailed,
    status_at,
};

/// Makes every copy's path unique: the embedded store caches an open handle by
/// path, so a reused path would hand a later selection the previous copy's file.
static COPIES: AtomicUsize = AtomicUsize::new(0);

fn copy_of(root: &Path, kind: &str) -> PathBuf {
    root.with_file_name(format!(
        "{}-{kind}-{}",
        root.file_name().expect("name").to_string_lossy(),
        COPIES.fetch_add(1, Ordering::Relaxed)
    ))
}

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

/// One entry of [`fingerprint`].
#[derive(Debug, PartialEq, Eq)]
struct Entry {
    path: String,
    kind: &'static str,
    mode: u32,
    mtime: (i64, i64),
    len: u64,
    content: u64,
}

/// Everything status must leave alone: every name, kind, mode, mtime (to the
/// nanosecond), size and content hash under `root`, `root` itself included.
/// A directory that cannot be read is recorded as such.
fn fingerprint(root: &Path) -> Vec<Entry> {
    fn visit(path: &Path, base: &Path, out: &mut Vec<Entry>) {
        let metadata = fs::symlink_metadata(path).expect("lstat");
        let relative = path
            .strip_prefix(base)
            .unwrap_or(path)
            .display()
            .to_string();
        let kind = if metadata.file_type().is_symlink() {
            "symlink"
        } else if metadata.is_dir() {
            "dir"
        } else {
            "file"
        };
        let mut hasher = DefaultHasher::new();
        if kind == "file" {
            fs::read(path).unwrap_or_default().hash(&mut hasher);
        } else if kind == "symlink" {
            fs::read_link(path).expect("readlink").hash(&mut hasher);
        }
        out.push(Entry {
            path: relative.clone(),
            kind,
            mode: metadata.mode(),
            mtime: (metadata.mtime(), metadata.mtime_nsec()),
            len: metadata.len(),
            content: hasher.finish(),
        });
        if kind == "dir" {
            match fs::read_dir(path) {
                Ok(children) => {
                    let mut names: Vec<_> =
                        children.map(|child| child.expect("entry").path()).collect();
                    names.sort();
                    for child in names {
                        visit(&child, base, out);
                    }
                }
                Err(_) => out.push(Entry {
                    path: format!("{relative}/<unreadable>"),
                    kind: "unreadable",
                    mode: 0,
                    mtime: (0, 0),
                    len: 0,
                    content: 0,
                }),
            }
        }
    }
    let mut out = Vec::new();
    visit(root, root, &mut out);
    out
}

/// Copies `from` to `to`, keeping symlinks as symlinks and every mode. A
/// directory is made writable while it is filled and gets its mode last.
fn copy_tree(from: &Path, to: &Path) {
    let metadata = fs::symlink_metadata(from).expect("lstat");
    if metadata.file_type().is_symlink() {
        std::os::unix::fs::symlink(fs::read_link(from).expect("readlink"), to).expect("symlink");
    } else if metadata.is_dir() {
        fs::create_dir(to).expect("mkdir");
        if fs::read_dir(from).is_ok() {
            for child in fs::read_dir(from).expect("read_dir") {
                let child = child.expect("entry");
                copy_tree(&child.path(), &to.join(child.file_name()));
            }
        }
        fs::set_permissions(to, fs::Permissions::from_mode(metadata.mode() & 0o7777))
            .expect("dir mode");
    } else {
        fs::copy(from, to).expect("copy");
        fs::set_permissions(to, fs::Permissions::from_mode(metadata.mode() & 0o7777))
            .expect("file mode");
    }
}

/// Gives every directory and file under `root` owner access again so the tree
/// can be copied and removed after a fixture made parts of it unreadable.
fn unlock(root: &Path) {
    if let Ok(metadata) = fs::symlink_metadata(root) {
        if metadata.file_type().is_symlink() {
            return;
        }
        let mode = metadata.mode() & 0o7777;
        let _ = fs::set_permissions(
            root,
            fs::Permissions::from_mode(mode | if metadata.is_dir() { 0o700 } else { 0o600 }),
        );
        if metadata.is_dir()
            && let Ok(children) = fs::read_dir(root)
        {
            for child in children.flatten() {
                unlock(&child.path());
            }
        }
    }
}

/// Removes a fixture whose modes the test restricted.
fn cleanup(root: &Path) {
    unlock(root);
    let _ = fs::remove_dir_all(root);
}

/// The recorded migrations of a store, read without creating files: an
/// `immutable` connection when the store has no `-wal` sibling (a closed store),
/// a plain read-only one otherwise (a store a handle still holds open).
#[cfg(feature = "embedded-memory")]
fn migrations(path: &Path) -> Option<Vec<String>> {
    let mut wal = path.as_os_str().to_os_string();
    wal.push("-wal");
    let connection = if Path::new(&wal).exists() {
        rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
    } else {
        rusqlite::Connection::open_with_flags(
            format!("file:{}?immutable=1", path.display()),
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY | rusqlite::OpenFlags::SQLITE_OPEN_URI,
        )
    };
    connection
        .and_then(|connection| {
            let mut statement =
                connection.prepare("SELECT version FROM schema_migrations ORDER BY version")?;
            statement
                .query_map([], |row| row.get::<_, String>(0))?
                .collect()
        })
        .ok()
}

#[cfg(not(feature = "embedded-memory"))]
fn migrations(_path: &Path) -> Option<Vec<String>> {
    None
}

fn selected_backend(selected: &Selected) -> &'static str {
    match selected {
        Selected::Port(port) => port.backend(),
        Selected::Unavailable(_) => "none",
    }
}

/// The directory directly under the temp dir that `scratch` created for `path`.
fn fixture_root(path: &Path) -> PathBuf {
    let temp = std::env::temp_dir();
    path.ancestors()
        .find(|ancestor| ancestor.parent() == Some(temp.as_path()))
        .expect("path is inside a scratch fixture")
        .to_path_buf()
}

/// Replaces the copy's root by the fixture's root, so texts that name the
/// database path compare equal.
fn normalize(text: &str, copy: &Path, root: &Path) -> String {
    text.replace(&copy.display().to_string(), &root.display().to_string())
}

/// What the real selection does to a copy of the fixture, set against the status.
fn agree_with_real_selection(status: &MemoryStatus, mode: Mode, bin: &Path, database: &Path) {
    let root = fixture_root(database);
    let relative = database.strip_prefix(&root).expect("inside the fixture");
    let copy = copy_of(&root, "copy");
    copy_tree(&root, &copy);
    let copy_database = copy.join(relative);
    let before = migrations(&copy_database);
    let copy_bin = copy.join(bin.strip_prefix(&root).unwrap_or(bin));
    let real = select_detailed(
        mode,
        resolver(if bin.starts_with(&root) {
            &copy_bin
        } else {
            bin
        }),
        Some(copy_database.clone()),
    );
    let after = migrations(&copy_database);
    let text = |value: &str| normalize(value, &copy, &root);
    // A predicted missing write permission (directory or file not writable) is
    // the status' own words; the real selection meets the same condition inside
    // Brain's open and reports that error instead. Both fail the same way, with
    // different text. Every other refusal is one text in both places.
    let predicted_write_failure = status
        .embedded_error
        .as_deref()
        .is_some_and(|error| error.contains("cannot be opened"));
    // The same pick, with the same words.
    match &real.selected {
        Ok(selected) => {
            assert_eq!(status.backend, selected_backend(selected), "{status:?}");
            assert_eq!(status.available, matches!(selected, Selected::Port(_)));
            if let Selected::Unavailable(reason) = selected
                && !predicted_write_failure
            {
                assert_eq!(status.reason.as_deref(), Some(text(reason).as_str()));
            }
        }
        Err(error) => {
            // `embedded` that cannot be used fails the command; status shows
            // the same text as the reason.
            assert_eq!(status.backend, "none", "{status:?}");
            if !predicted_write_failure {
                assert_eq!(status.reason.as_deref(), Some(text(error).as_str()));
            }
        }
    }
    if mode != Mode::Process {
        if predicted_write_failure {
            assert!(
                real.embedded_error.is_some(),
                "the open fails too: {status:?}"
            );
        } else {
            assert_eq!(
                status.embedded_error,
                real.embedded_error.as_deref().map(text),
                "{status:?}"
            );
        }
    }
    // The schema action is what the real open then does to the file.
    match status.schema_action {
        "migrate_on_first_use" => {
            assert_ne!(before, after, "the open migrates ({status:?})");
            assert_eq!(status.schema_state, "older");
        }
        "none" | "refuse" => {
            assert_eq!(
                before, after,
                "the open leaves the schema alone ({status:?})"
            );
        }
        other => panic!("unknown schema_action {other}"),
    }
    cleanup(&copy);
}

/// Brain's own open as the oracle for the preconditions. The predicate may only
/// refuse what Brain's `Store::open` cannot open, and only an open that it
/// allows may succeed. A newer schema is out of scope: Brain's open would
/// accept and migrate it, which is why Desktop refuses it first.
#[cfg(feature = "embedded-memory")]
fn brain_open_succeeds(root: &Path, database: &Path) -> bool {
    let relative = database.strip_prefix(root).expect("inside the fixture");
    let copy = copy_of(root, "oracle");
    copy_tree(root, &copy);
    let opened = symbrain_memory::Store::open(&copy.join(relative)).is_ok();
    cleanup(&copy);
    opened
}

/// `unchecked` because the look would have had to write (not because the file's
/// metadata failed): see `memory_store::choose_probe`.
fn is_conservative_unchecked(status: &MemoryStatus) -> bool {
    status.schema_state == "unchecked"
        && status.database_exists == Some(true)
        && status.embedded_error.as_deref().is_some_and(|error| {
            error.contains("without writing") || error.contains("could delete")
        })
}

/// One mode's status: write-free on the fixture, then checked against the real
/// selection on a copy. `bin` holds (or lacks) a `symmemory` tool.
fn status_and_select(mode: Mode, bin: &Path, database: &Path) -> MemoryStatus {
    let root = fixture_root(database);
    let before = fingerprint(&root);
    let status = status_at(mode, &resolver(bin), Some(database.to_path_buf()));
    assert_eq!(
        fingerprint(&root),
        before,
        "status must not create, change, chmod or remove anything"
    );
    // The one documented divergence: a database whose schema cannot be read
    // without writing is reported as `unchecked` and predicted as refused
    // (conservative), although Brain's open may well succeed. The tests of those
    // fixtures assert the real behaviour explicitly instead of agreement.
    if is_conservative_unchecked(&status) {
        return status;
    }
    agree_with_real_selection(&status, mode, bin, database);
    #[cfg(feature = "embedded-memory")]
    if status.schema_state != "newer" && mode != Mode::Process {
        let predicted_open = status.schema_action != "refuse";
        // The metadata-error fixture cannot be copied through; its refusal
        // comes from the inspection itself.
        if status.database_exists == Some(true) && fs::metadata(database).is_ok() {
            assert_eq!(
                brain_open_succeeds(&root, database),
                predicted_open,
                "the precondition predicate and Brain's open disagree: {status:?}"
            );
        }
    }
    status
}

#[cfg(feature = "embedded-memory")]
/// Creates a store without going through `memory_store::open`, whose
/// per-process handle cache would leave a handle (and WAL files) open and make
/// a later `select_detailed` reuse it instead of opening the file as a fresh
/// process (the real command) does.
fn create_database_uncached(path: &Path) {
    fs::create_dir_all(path.parent().expect("parent")).expect("data dir");
    drop(symbrain_memory::Store::open(path).expect("create store"));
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

/// Drops the last recorded migration, so the file reads as an older schema.
#[cfg(feature = "embedded-memory")]
fn make_older(path: &Path) {
    rusqlite::Connection::open(path)
        .expect("open")
        .execute(
            "DELETE FROM schema_migrations WHERE version=(SELECT MAX(version) FROM schema_migrations)",
            [],
        )
        .expect("drop the last recorded migration");
}

/// Restores a path's mode on drop so a failing assertion cannot leave an
/// unreadable scratch directory behind.
#[cfg(feature = "embedded-memory")]
struct RestoreMode(PathBuf, u32);

#[cfg(feature = "embedded-memory")]
fn restore_on_drop(path: &Path, mode: u32) -> RestoreMode {
    RestoreMode(path.to_path_buf(), mode)
}

#[cfg(feature = "embedded-memory")]
impl Drop for RestoreMode {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(self.1));
    }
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
            "schema_action",
            "schema_state"
        ]
    );
    assert_eq!(value["mode"], "auto");
    assert_eq!(value["schema_action"], "none");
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
    assert_eq!(missing.schema_action, "none");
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
    assert_eq!(process.schema_action, "none");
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
    create_database_uncached(&database);
    let alone = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((alone.backend, alone.available), ("embedded", true));
    assert_eq!(alone.database_exists, Some(true));
    assert_eq!(alone.schema_state, "current");
    assert_eq!(alone.schema_action, "none");
    assert!(alone.reason.is_none() && alone.embedded_error.is_none());
    assert!(!alone.process_tool);
    with_tool(&root.join("bin"));
    let both = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(both.backend, "embedded", "the existing database wins");
    assert!(both.process_tool);
    cleanup(&root);
}

/// An older database in a writable file: embedded, and the first memory command
/// migrates it. Status itself leaves the file untouched (the fingerprint check
/// in `status_and_select`); the real selection on a copy migrates it, which is
/// what `schema_action` announces.
#[cfg(feature = "embedded-memory")]
#[test]
fn an_older_writable_database_is_predicted_embedded_and_will_migrate() {
    let root = scratch("older");
    let database = root.join("memory.db");
    create_database_uncached(&database);
    make_older(&database);
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(none.schema_state, "older");
    assert_eq!(none.schema_action, "migrate_on_first_use");
    assert_eq!(
        (none.backend, none.available),
        ("embedded", true),
        "{none:?}"
    );
    assert!(none.embedded_error.is_none() && none.reason.is_none());
    with_tool(&root.join("bin"));
    let with_process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(with_process.backend, "embedded");
    assert_eq!(with_process.schema_action, "migrate_on_first_use");
    let explicit = status_and_select(Mode::Embedded, &root.join("bin"), &database);
    assert_eq!(explicit.schema_action, "migrate_on_first_use");
    // `process` does not open the database, so it migrates nothing.
    let process = status_and_select(Mode::Process, &root.join("bin"), &database);
    assert_eq!(process.schema_state, "older");
    assert_eq!(process.schema_action, "none");
    cleanup(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_newer_database_falls_back_with_its_reason_and_stays_untouched() {
    let root = scratch("newer");
    let database = root.join("memory.db");
    create_database_uncached(&database);
    record_future_migration(&database);
    // No tool: unavailable, naming both the frozen text and the refusal.
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((none.backend, none.available), ("none", false));
    assert_eq!(none.schema_state, "newer");
    assert_eq!(none.schema_action, "refuse");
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
    assert_eq!(process.schema_action, "refuse");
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
    cleanup(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_file_that_is_not_a_database_is_unreadable() {
    let root = scratch("garbage");
    let database = root.join("memory.db");
    fs::write(&database, b"this is not an sqlite database, not even close").expect("garbage");
    let status = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(status.schema_state, "unreadable");
    assert_eq!(status.schema_action, "refuse");
    assert_eq!(status.database_exists, Some(true));
    assert_eq!(status.backend, "none");
    assert!(
        status
            .embedded_error
            .expect("error")
            .contains("failed to inspect memory database")
    );
    cleanup(&root);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn embedded_mode_without_a_database_is_available_and_creates_nothing() {
    let root = scratch("embedded-absent");
    let database = root.join("data").join("memory.db");
    let status = status_and_select(Mode::Embedded, &root.join("none"), &database);
    assert_eq!((status.backend, status.available), ("embedded", true));
    assert_eq!(status.database_exists, Some(false));
    assert_eq!(status.schema_action, "none");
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
    create_database_uncached(&database);
    fs::set_permissions(&data, fs::Permissions::from_mode(0o000)).expect("chmod 000");
    let restore = restore_on_drop(&data, 0o755);
    if fs::metadata(&database).is_ok() {
        // Running as root: permissions do not apply, the case cannot occur.
        drop(restore);
        cleanup(&root);
        return;
    }
    // Auto, no tool: unavailable with both texts.
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(none.database_exists, None, "unknown, not false");
    assert_eq!(none.schema_state, "unchecked");
    assert_eq!(none.schema_action, "refuse");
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
    // Explicit embedded: failure, same text as the real selection.
    let embedded = status_and_select(Mode::Embedded, &root.join("bin"), &database);
    assert_eq!(embedded.backend, "none");
    assert!(
        embedded
            .reason
            .expect("reason")
            .contains("failed to inspect memory database")
    );
    drop(restore);
    cleanup(&root);
}

/// P4-fix I-1, red on the parallel re-implementation (fix-run1) and kept red on
/// a status that only reads the schema: an older database in a read-only file
/// passes the read-only schema look, but the migration cannot be written.
/// Status shows the fallback the real selection takes, and leaves the file's
/// mode alone (the real open would `chmod` it).
#[cfg(feature = "embedded-memory")]
#[test]
fn an_older_database_in_a_read_only_file_is_not_reported_as_embedded() {
    let root = scratch("readonly-older");
    let database = root.join("memory.db");
    create_database_uncached(&database);
    make_older(&database);
    fs::set_permissions(&database, fs::Permissions::from_mode(0o444)).expect("chmod 444");
    if fs::OpenOptions::new().write(true).open(&database).is_ok() {
        // Running as root: permissions do not apply, the case cannot occur.
        cleanup(&root);
        return;
    }
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(none.schema_state, "older", "the file itself reads fine");
    assert_eq!(none.schema_action, "refuse");
    assert_eq!((none.backend, none.available), ("none", false), "{none:?}");
    let error = none.embedded_error.clone().expect("the open failure");
    assert!(error.contains("read-only"), "{error}");
    let reason = none.reason.expect("reason");
    assert!(reason.starts_with(PROCESS_UNAVAILABLE), "{reason}");
    assert!(reason.contains("embedded memory unavailable"), "{reason}");
    with_tool(&root.join("bin"));
    let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(
        process.backend, "process",
        "falls back like the real selection"
    );
    assert!(
        process.embedded_error.is_some(),
        "the refusal stays visible"
    );
    let embedded = status_and_select(Mode::Embedded, &root.join("bin"), &database);
    assert_eq!((embedded.backend, embedded.available), ("none", false));
    assert_eq!(
        fs::metadata(&database).expect("stat").mode() & 0o777,
        0o444,
        "status did not chmod the file"
    );
    cleanup(&root);
}

/// A current database in a read-only file: the real open succeeds (nothing needs
/// writing; it sets the mode to 0600), so the prediction is embedded. Status
/// itself leaves the mode at 0444. Pins agreement with the real open, not a
/// policy.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_current_read_only_file_is_predicted_embedded_and_not_chmoded_by_status() {
    let root = scratch("readonly-current");
    let database = root.join("memory.db");
    create_database_uncached(&database);
    fs::set_permissions(&database, fs::Permissions::from_mode(0o444)).expect("chmod 444");
    let status = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(status.schema_state, "current");
    assert_eq!(status.schema_action, "none");
    assert_eq!((status.backend, status.available), ("embedded", true));
    assert_eq!(
        fs::metadata(&database).expect("stat").mode() & 0o777,
        0o444,
        "status did not chmod the file"
    );
    cleanup(&root);
}

/// A database in a read-only directory cannot create its WAL files: the real
/// open fails and status shows the fallback.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_database_in_a_read_only_directory_is_not_reported_as_embedded() {
    for older in [false, true] {
        let root = scratch("readonly-dir");
        let data = root.join("data");
        let database = data.join("memory.db");
        create_database_uncached(&database);
        if older {
            make_older(&database);
        }
        fs::set_permissions(&data, fs::Permissions::from_mode(0o555)).expect("chmod 555");
        let restore = restore_on_drop(&data, 0o755);
        if fs::write(data.join("probe"), b"x").is_ok() {
            // Running as root: permissions do not apply, the case cannot occur.
            drop(restore);
            cleanup(&root);
            return;
        }
        let none = status_and_select(Mode::Auto, &root.join("none"), &database);
        assert_eq!((none.backend, none.available), ("none", false), "{none:?}");
        assert_eq!(none.schema_action, "refuse");
        let error = none.embedded_error.expect("the open failure");
        assert!(error.contains("not writable"), "{error}");
        with_tool(&root.join("bin"));
        let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
        assert_eq!(process.backend, "process");
        drop(restore);
        cleanup(&root);
    }
}

/// P4-fix I-1, red on the parallel re-implementation: the read-only look opens a
/// database through a symlinked directory, but Brain's open refuses a non-root
/// symlink in the path.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_database_behind_a_symlinked_directory_is_refused_like_the_real_open() {
    let root = scratch("symlink");
    let real = root.join("real");
    create_database_uncached(&real.join("memory.db"));
    // A relative target keeps the fixture copyable.
    std::os::unix::fs::symlink("real", root.join("link")).expect("symlink");
    let database = root.join("link").join("memory.db");
    let none = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!((none.backend, none.available), ("none", false), "{none:?}");
    assert_eq!(none.schema_state, "current", "the file reads fine");
    assert_eq!(none.schema_action, "refuse");
    let error = none.embedded_error.expect("the refusal");
    assert!(error.contains("symbolic link"), "{error}");
    with_tool(&root.join("bin"));
    let process = status_and_select(Mode::Auto, &root.join("bin"), &database);
    assert_eq!(process.backend, "process");
    cleanup(&root);
}

/// Which WAL siblings a fixture database has next to it.
#[cfg(feature = "embedded-memory")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Siblings {
    /// `-wal` only: a crashed writer's log, no shared memory.
    WalOnly,
    /// `-shm` only: the log is gone (checkpointed), shared memory is left.
    ShmOnly,
    /// Both, as a database in use looks on disk.
    Both,
}

#[cfg(feature = "embedded-memory")]
fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut sibling = path.as_os_str().to_os_string();
    sibling.push(suffix);
    PathBuf::from(sibling)
}

/// The statement a writer leaves in the log: an older schema (the newest
/// migration deleted) or a harmless change of a page.
#[cfg(feature = "embedded-memory")]
fn logged_change(older: bool) -> &'static str {
    if older {
        "DELETE FROM schema_migrations WHERE version=(SELECT MAX(version) FROM schema_migrations)"
    } else {
        "UPDATE schema_migrations SET version=version"
    }
}

/// A live writer: WAL mode, no automatic checkpoint, one change that only the
/// log holds (so the main file alone does not show it).
#[cfg(feature = "embedded-memory")]
fn live_writer(database: &Path, older: bool) -> rusqlite::Connection {
    let writer = rusqlite::Connection::open(database).expect("writer");
    writer
        .execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
        .expect("wal mode");
    writer
        .execute(logged_change(older), [])
        .expect("change held by the log");
    writer
}

/// A fixture directory whose database has exactly the requested siblings,
/// snapshotted from a live writer (a clean close would remove them).
#[cfg(feature = "embedded-memory")]
fn sibling_fixture(name: &str, siblings: Siblings, older: bool) -> (PathBuf, PathBuf) {
    let source = scratch(&format!("{name}-src"));
    let origin = source.join("memory.db");
    create_database_uncached(&origin);
    let writer = live_writer(&origin, older);
    if siblings == Siblings::ShmOnly {
        // The main file now holds everything; the log is empty and not copied.
        writer
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
            .expect("checkpoint");
    }
    let root = scratch(name);
    let database = root.join("memory.db");
    fs::copy(&origin, &database).expect("copy database");
    if siblings != Siblings::ShmOnly {
        fs::copy(with_suffix(&origin, "-wal"), with_suffix(&database, "-wal")).expect("copy -wal");
    }
    if siblings != Siblings::WalOnly {
        fs::copy(with_suffix(&origin, "-shm"), with_suffix(&database, "-shm")).expect("copy -shm");
    }
    drop(writer);
    let _ = fs::remove_dir_all(&source);
    (root, database)
}

#[cfg(feature = "embedded-memory")]
fn listing(dir: &Path) -> Vec<String> {
    let mut names: Vec<String> = fs::read_dir(dir)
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
    names
}

/// What the real selection does on a copy of the fixture: `(backend, embedded error)`.
#[cfg(feature = "embedded-memory")]
fn real_selection_on_copy(
    root: &Path,
    database: &Path,
    mode: Mode,
) -> (&'static str, Option<String>) {
    let copy = copy_of(root, "real");
    copy_tree(root, &copy);
    let real = select_detailed(
        mode,
        resolver(&copy.join("none")),
        Some(copy.join(database.strip_prefix(root).expect("inside"))),
    );
    let backend = match &real.selected {
        Ok(selected) => selected_backend(selected),
        Err(_) => "none",
    };
    cleanup(&copy);
    (backend, real.embedded_error)
}

/// P4-fix4 I-1. Status must not write in any WAL state: not a byte, mode, mtime
/// or name of the database, `-wal`, `-shm` or the directory changes across the
/// whole look, which includes opening and closing the probe connection. Red on
/// the previous probe (a plain read-only connection whenever one sibling
/// existed): it created the missing `-shm`/`-wal` and touched shared memory.
///
/// * `-wal` only: SQLite cannot read it without creating `-shm`, so status
///   does not open it and reports `unchecked` (conservative: Brain's open
///   would succeed).
/// * `-shm` only: read as `immutable` (no log exists to miss); no `-wal` is
///   created, which a plain read-only connection would do.
/// * both: read with `readonly_shm=1`; an older schema that only the log holds
///   is seen.
#[cfg(feature = "embedded-memory")]
#[test]
fn every_wal_sibling_state_is_inspected_without_a_single_write() {
    for older in [false, true] {
        for siblings in [Siblings::WalOnly, Siblings::ShmOnly, Siblings::Both] {
            let (root, database) = sibling_fixture("siblings", siblings, older);
            let names = listing(&root);
            let before = fingerprint(&root);
            for mode in [Mode::Auto, Mode::Embedded] {
                let status = status_and_select(mode, &root.join("none"), &database);
                let label = format!("{siblings:?} older={older} {mode:?}: {status:?}");
                assert_eq!(status.database_exists, Some(true), "{label}");
                match siblings {
                    Siblings::WalOnly => {
                        assert_eq!(status.schema_state, "unchecked", "{label}");
                        assert_eq!(status.schema_action, "refuse", "{label}");
                        assert!(
                            status
                                .embedded_error
                                .as_deref()
                                .is_some_and(|error| error.contains("without writing")),
                            "{label}"
                        );
                    }
                    Siblings::ShmOnly | Siblings::Both => {
                        let expected = if older { "older" } else { "current" };
                        assert_eq!(status.schema_state, expected, "{label}");
                        assert_eq!(status.backend, "embedded", "{label}");
                        assert_eq!(
                            status.schema_action,
                            if older {
                                "migrate_on_first_use"
                            } else {
                                "none"
                            },
                            "{label}"
                        );
                    }
                }
            }
            assert_eq!(
                listing(&root),
                names,
                "{siblings:?}: no file added or removed"
            );
            assert_eq!(fingerprint(&root), before, "{siblings:?} older={older}");
            if siblings == Siblings::WalOnly {
                // The conservative answer: the real open proceeds (it creates -shm).
                let (backend, error) = real_selection_on_copy(&root, &database, Mode::Auto);
                assert_eq!((backend, error), ("embedded", None), "{older}");
            }
            cleanup(&root);
        }
    }
}

/// P4-fix4 I-1 with a writer that stays open the whole time: the `-wal` and
/// `-shm` are live, the writer's change is only in the log. Status reads it
/// (an older schema is visible) and changes nothing; afterwards the writer
/// still works, so no lock or read mark was disturbed.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_database_held_open_by_a_live_writer_is_inspected_without_a_write() {
    for older in [false, true] {
        let root = scratch("live-writer");
        let database = root.join("memory.db");
        create_database_uncached(&database);
        let mut writer = spawn_live_writer(&database, older);
        assert!(with_suffix(&database, "-wal").exists() && with_suffix(&database, "-shm").exists());
        let names = listing(&root);
        let before = fingerprint(&root);
        for _ in 0..2 {
            let status = status_and_select(Mode::Auto, &root.join("none"), &database);
            assert_eq!(
                (status.backend, status.schema_state),
                ("embedded", if older { "older" } else { "current" }),
                "{status:?}"
            );
            assert_eq!(
                status.schema_action,
                if older {
                    "migrate_on_first_use"
                } else {
                    "none"
                }
            );
            assert_eq!(listing(&root), names);
            assert_eq!(fingerprint(&root), before, "older={older}");
        }
        // The writer must still be alive and well (its lock and the log were
        // not disturbed) until its stdin closes.
        assert!(writer.try_wait().expect("poll").is_none(), "writer alive");
        drop(writer.stdin.take());
        assert!(writer.wait().expect("writer exit").success());
        cleanup(&root);
    }
}

/// The writer half of the live-writer test: a separate process (this test
/// binary run again) that holds the database open with the change only in the
/// log, announces it and waits until its stdin closes. A writer inside the
/// status process would share its `-shm` mapping with the probe (SQLite keeps
/// one per process and file), which hides what a real second process does.
#[cfg(feature = "embedded-memory")]
#[test]
fn live_writer_child() {
    use std::io::{Read, Write};

    let Ok(spec) = std::env::var("SYMDESK_STATUS_WRITER") else {
        return;
    };
    let (kind, database) = spec.split_once(':').expect("spec");
    let writer = live_writer(Path::new(database), kind == "older");
    println!("WRITER-READY");
    std::io::stdout().flush().expect("flush");
    let mut sink = Vec::new();
    let _ = std::io::stdin().read_to_end(&mut sink);
    drop(writer);
}

/// Starts [`live_writer_child`] and returns once it holds the database.
#[cfg(feature = "embedded-memory")]
fn spawn_live_writer(database: &Path, older: bool) -> std::process::Child {
    use std::io::{BufRead, BufReader};
    use std::process::{Command, Stdio};

    let mut child = Command::new(std::env::current_exe().expect("test binary"))
        .args([
            "--exact",
            "live_writer_child",
            "--nocapture",
            "--test-threads=1",
        ])
        .env(
            "SYMDESK_STATUS_WRITER",
            format!(
                "{}:{}",
                if older { "older" } else { "current" },
                database.display()
            ),
        )
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("spawn writer");
    // The pipe stays open inside `child`, so the writer can finish its own
    // output (the harness prints a summary) without a broken pipe.
    let mut lines = BufReader::new(child.stdout.as_mut().expect("stdout")).lines();
    loop {
        let line = lines.next().expect("writer output").expect("line");
        // The harness starts the line ("test live_writer_child ... ").
        if line.contains("WRITER-READY") {
            break;
        }
    }
    drop(lines);
    child
}

/// The same process holding the database through the store cache: a probe
/// would share that handle's `-shm` mapping, so status does not open it.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_database_this_process_holds_open_is_not_probed() {
    let root = scratch("held-here");
    let database = root.join("memory.db");
    create_database_uncached(&database);
    let held = symdesk_service::memory_store::open(&database).expect("cached open");
    assert!(with_suffix(&database, "-shm").exists());
    let before = fingerprint(&root);
    let status = status_at(
        Mode::Auto,
        &resolver(&root.join("none")),
        Some(database.clone()),
    );
    assert_eq!(status.schema_state, "unchecked", "{status:?}");
    assert!(
        status
            .embedded_error
            .as_deref()
            .is_some_and(|error| error.contains("holds it open")),
        "{status:?}"
    );
    assert_eq!(fingerprint(&root), before, "not a byte of -shm changed");
    drop(held);
    cleanup(&root);
}

/// An empty main file with a `-wal` is not opened: SQLite deletes such a log
/// (`pagerOpenWalIfPresent`), so the status reports `unchecked`.
#[cfg(feature = "embedded-memory")]
#[test]
fn an_empty_database_file_with_a_log_is_not_opened() {
    let root = scratch("empty-with-log");
    let database = root.join("memory.db");
    fs::write(&database, b"").expect("empty file");
    fs::write(with_suffix(&database, "-wal"), b"log bytes").expect("log");
    let before = fingerprint(&root);
    let status = status_and_select(Mode::Auto, &root.join("none"), &database);
    assert_eq!(status.schema_state, "unchecked", "{status:?}");
    assert!(
        status
            .embedded_error
            .as_deref()
            .is_some_and(|error| error.contains("could delete")),
        "{status:?}"
    );
    assert_eq!(
        fingerprint(&root),
        before,
        "the -wal is still there, unchanged"
    );
    cleanup(&root);
}

/// P4-fix4 I-3, red on the previous shared predicate: a current database whose
/// `-wal` and `-shm` already exist and are writable opens through Brain's
/// `Store::open` even when its directory is read-only. The real selection must
/// open it (it used to refuse, a behaviour change), and the status predicts
/// the same. An older database in that state migrates (the files are writable).
#[cfg(feature = "embedded-memory")]
#[test]
fn an_existing_wal_database_in_a_read_only_directory_opens_like_brains_open() {
    for older in [false, true] {
        let (root, database) = sibling_fixture("readonly-dir-wal", Siblings::Both, older);
        fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).expect("chmod 555");
        let restore = restore_on_drop(&root, 0o755);
        if fs::write(root.join("probe"), b"x").is_ok() {
            // Running as root: permissions do not apply, the case cannot occur.
            drop(restore);
            cleanup(&root);
            return;
        }
        assert!(
            brain_open_succeeds(&root, &database),
            "Brain's open succeeds here (older={older})"
        );
        // The real selection does what Brain's open does.
        let (backend, error) = real_selection_on_copy(&root, &database, Mode::Auto);
        assert_eq!((backend, error), ("embedded", None), "older={older}");
        let (backend, error) = real_selection_on_copy(&root, &database, Mode::Embedded);
        assert_eq!((backend, error), ("embedded", None), "older={older}");
        // And so does the prediction, without writing.
        let status = status_and_select(Mode::Auto, &root.join("none"), &database);
        assert_eq!(
            (status.backend, status.available),
            ("embedded", true),
            "{status:?}"
        );
        assert_eq!(
            status.schema_action,
            if older {
                "migrate_on_first_use"
            } else {
                "none"
            }
        );
        drop(restore);
        cleanup(&root);
    }
}

/// The other half of I-3 in a read-only directory: without both writable
/// siblings Brain's open cannot create what WAL setup needs and fails; the
/// prediction says so, and so does the real selection (its own error text).
/// Siblings that exist but are read-only still let a current database open
/// (they are only read) and stop an older one from migrating.
#[cfg(feature = "embedded-memory")]
#[test]
fn a_read_only_directory_without_writable_wal_files_is_predicted_as_refused() {
    for siblings in [Siblings::WalOnly, Siblings::ShmOnly] {
        let (root, database) = sibling_fixture("readonly-dir-partial", siblings, false);
        fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).expect("chmod 555");
        let restore = restore_on_drop(&root, 0o755);
        if fs::write(root.join("probe"), b"x").is_ok() {
            drop(restore);
            cleanup(&root);
            return;
        }
        assert!(
            !brain_open_succeeds(&root, &database),
            "Brain's open cannot create the missing sibling ({siblings:?})"
        );
        let status = status_and_select(Mode::Auto, &root.join("none"), &database);
        assert_eq!(
            (status.backend, status.available),
            ("none", false),
            "{status:?}"
        );
        assert_eq!(status.schema_action, "refuse", "{siblings:?}");
        drop(restore);
        cleanup(&root);
    }
    // Existing but read-only siblings in a read-only directory: SQLite reads
    // through them, so a current database opens; an older one cannot migrate.
    // `status_and_select` checks each prediction against Brain's own open.
    for older in [false, true] {
        let (root, database) = sibling_fixture("readonly-dir-readonly-wal", Siblings::Both, older);
        for suffix in ["-wal", "-shm"] {
            fs::set_permissions(
                with_suffix(&database, suffix),
                fs::Permissions::from_mode(0o444),
            )
            .expect("chmod 444");
        }
        fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).expect("chmod 555");
        let restore = restore_on_drop(&root, 0o755);
        if fs::write(root.join("probe"), b"x").is_ok()
            || fs::OpenOptions::new()
                .write(true)
                .open(with_suffix(&database, "-wal"))
                .is_ok()
        {
            drop(restore);
            cleanup(&root);
            return;
        }
        let status = status_and_select(Mode::Auto, &root.join("none"), &database);
        assert_eq!(
            status.schema_action,
            if older { "refuse" } else { "none" },
            "{status:?}"
        );
        drop(restore);
        cleanup(&root);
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
    assert_eq!(status.schema_action, "none");
    assert!(status.reason.expect("reason").contains("embedded-memory"));
    assert!(!database.exists());
    let _ = fs::remove_dir_all(&root);
}
