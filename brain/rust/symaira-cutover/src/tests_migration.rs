//! Tests for the one-time copy into the unified XDG layout.
use std::fs;
use std::path::Path;

use crate::Outcome;
use crate::migration::{Pair, ensure};

fn pair(dir: &Path, label: &'static str, old: &str, new: &str) -> Pair {
    Pair {
        label,
        from: dir.join(old),
        to: dir.join(new),
    }
}

#[test]
fn copies_old_roots_once_and_verifies_content() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pairs = vec![
        pair(root, "config", "old-config", "new-config"),
        pair(root, "data", "old-data", "new-data"),
    ];
    fs::create_dir(&pairs[0].from).unwrap();
    fs::write(pairs[0].from.join("config.toml"), "vault = 'x'\n").unwrap();
    fs::create_dir(&pairs[1].from).unwrap();
    fs::write(pairs[1].from.join("db.bin"), b"\x00\x01state").unwrap();

    assert!(matches!(
        ensure("symaira-layout", &pairs, &store).unwrap(),
        Outcome::Created { files: 2, .. }
    ));
    assert_eq!(
        fs::read(pairs[0].to.join("config.toml")).unwrap(),
        b"vault = 'x'\n"
    );
    assert_eq!(
        fs::read(pairs[1].to.join("db.bin")).unwrap(),
        b"\x00\x01state"
    );
    assert!(
        pairs[0].from.join("config.toml").exists(),
        "copy must never move"
    );
    assert!(store.join("symaira-layout.json").is_file());
    assert_eq!(
        ensure("symaira-layout", &pairs, &store).unwrap(),
        Outcome::AlreadyDone
    );
}

#[test]
fn new_root_wins_and_old_root_is_left_untouched() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "config", "old-config", "new-config");
    fs::create_dir(&pair.from).unwrap();
    fs::write(pair.from.join("config.toml"), "old").unwrap();
    fs::create_dir(&pair.to).unwrap();
    fs::write(pair.to.join("config.toml"), "new").unwrap();

    assert_eq!(
        ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap(),
        Outcome::NoState
    );
    assert_eq!(fs::read(pair.to.join("config.toml")).unwrap(), b"new");
    assert_eq!(fs::read(pair.from.join("config.toml")).unwrap(), b"old");
    assert!(store.join("symaira-layout.json").is_file());
}

#[test]
fn resumes_a_partial_copy() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "config", "old-config", "new-config");
    fs::create_dir(&pair.from).unwrap();
    fs::write(pair.from.join("config.toml"), "old").unwrap();

    // A killed run left the source file in the partial tree already.
    let partial = store.join(".symaira-layout-resume.partial/config");
    crate::create_private_dir(&partial).unwrap();
    fs::copy(pair.from.join("config.toml"), partial.join("config.toml")).unwrap();
    let source_meta = fs::metadata(pair.from.join("config.toml")).unwrap();
    let when = source_meta.modified().unwrap();
    fs::File::options()
        .write(true)
        .open(partial.join("config.toml"))
        .unwrap()
        .set_times(fs::FileTimes::new().set_accessed(when).set_modified(when))
        .unwrap();

    assert!(matches!(
        ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap(),
        Outcome::Created { files: 1, .. }
    ));
    assert_eq!(fs::read(pair.to.join("config.toml")).unwrap(), b"old");
    let marker = fs::read_to_string(store.join("symaira-layout.json")).unwrap();
    assert!(marker.contains("\"state\": \"copied\""), "{marker}");
    assert!(
        !store.join(".symaira-layout-resume.partial").exists(),
        "the staged tree is removed after a successful commit"
    );
}

/// C1: a new root created by another command while the copy is running must
/// not be silently treated as "new wins". The marker may only say `copied`
/// when every root was actually copied or was present before the migration.
#[test]
fn a_new_root_created_during_the_copy_fails_the_marker() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "config", "old-config", "new-config");
    fs::create_dir(&pair.from).unwrap();
    for index in 0..40 {
        fs::write(
            pair.from.join(format!("slow-{index:04}.db")),
            vec![7_u8; 4096],
        )
        .unwrap();
    }
    let intruder = pair.to.clone();
    let writer = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(350));
        fs::create_dir_all(&intruder).unwrap();
        fs::write(intruder.join("config.toml"), "raced").unwrap();
    });
    let outcome = ensure("symaira-layout", std::slice::from_ref(&pair), &store);
    writer.join().unwrap();
    assert!(
        outcome.is_err(),
        "a root created mid-copy must not count as pre-existing: {outcome:?}"
    );
    let marker = store.join("symaira-layout.json");
    assert!(!marker.exists(), "no copied marker after a raced root");
    assert_eq!(fs::read(pair.to.join("config.toml")).unwrap(), b"raced");
    assert!(
        !temp_leftovers(&store),
        "a failed commit must not leave a second full copy behind"
    );
}

/// C1: the marker records which roots were skipped because they pre-existed
/// the migration, and which were copied.
#[test]
fn marker_records_preexisting_roots_and_copied_roots() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let copied = pair(root, "config", "old-config", "new-config");
    let skipped = pair(root, "data", "old-data", "new-data");
    for pair in [&copied, &skipped] {
        fs::create_dir(&pair.from).unwrap();
        fs::write(pair.from.join("state"), "old").unwrap();
    }
    fs::create_dir(&skipped.to).unwrap();
    fs::write(skipped.to.join("state"), "pre-existing").unwrap();

    let outcome = ensure("symaira-layout", &[copied.clone(), skipped.clone()], &store).unwrap();
    assert!(matches!(outcome, Outcome::Created { .. }), "{outcome:?}");
    let marker: serde_json::Value =
        serde_json::from_slice(&fs::read(store.join("symaira-layout.json")).unwrap()).unwrap();
    assert_eq!(marker["state"], "copied");
    assert_eq!(marker["roots_copied"], serde_json::json!(["config"]));
    assert_eq!(
        marker["roots_skipped_preexisting"],
        serde_json::json!(["data"])
    );
    assert_eq!(fs::read(skipped.to.join("state")).unwrap(), b"pre-existing");
    assert_eq!(fs::read(copied.to.join("state")).unwrap(), b"old");
}

/// C1: a second process waits for the live copy instead of proceeding with
/// an empty new layout.
#[test]
fn a_second_run_waits_for_the_live_copy() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "config", "old-config", "new-config");
    fs::create_dir(&pair.from).unwrap();
    for index in 0..40 {
        fs::write(
            pair.from.join(format!("slow-{index:04}.db")),
            vec![7_u8; 4096],
        )
        .unwrap();
    }
    let first = std::thread::spawn({
        let store = store.clone();
        let pair = pair.clone();
        move || ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap()
    });
    std::thread::sleep(std::time::Duration::from_millis(150));
    let second = ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap();
    assert!(
        !matches!(second, Outcome::InProgress),
        "the second run must wait, not proceed: {second:?}"
    );
    assert!(matches!(first.join().unwrap(), Outcome::Created { .. }));
    assert_eq!(
        fs::read(pair.to.join("slow-0000.db")).unwrap(),
        vec![7_u8; 4096]
    );
}

fn temp_leftovers(store: &std::path::Path) -> bool {
    fs::read_dir(store).unwrap().any(|entry| {
        entry
            .unwrap()
            .file_name()
            .to_string_lossy()
            .contains("symaira-migrate")
    })
}

/// I2: a checkpoint racing between the `.db` and `-wal` file copies must not
/// produce a database that lost committed frames.
#[test]
fn wal_group_is_copied_consistently_when_a_checkpoint_races() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "data", "old-data", "new-data");
    fs::create_dir(&pair.from).unwrap();
    let db = pair.from.join("default.db");
    let connection = rusqlite::Connection::open(&db).unwrap();
    connection
        .execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE notes (id INTEGER PRIMARY KEY);")
        .unwrap();
    for id in 0..50 {
        connection
            .execute("INSERT INTO notes (id) VALUES (?1)", [id])
            .unwrap();
    }
    assert!(
        pair.from.join("default.db-wal").exists(),
        "prepared WAL frames"
    );

    crate::tests_wal::arm(Box::new(move || {
        connection
            .execute_batch("PRAGMA wal_checkpoint(TRUNCATE); INSERT INTO notes (id) VALUES (50);")
            .unwrap();
        // Keep the writer alive so the WAL group exists for the retry.
        std::mem::forget(connection);
    }));

    let outcome = ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap();
    assert!(matches!(outcome, Outcome::Created { .. }), "{outcome:?}");
    let copied = rusqlite::Connection::open(pair.to.join("default.db")).unwrap();
    let count: i64 = copied
        .query_row("SELECT count(*) FROM notes", [], |row| row.get(0))
        .unwrap();
    assert_eq!(count, 51, "the copy must contain the committed WAL frames");
    let integrity: String = copied
        .query_row("PRAGMA integrity_check", [], |row| row.get(0))
        .unwrap();
    assert_eq!(integrity, "ok");
}

#[test]
fn a_live_lock_holder_waits_then_copies() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let store = root.join("store");
    let pair = pair(root, "config", "old-config", "new-config");
    fs::create_dir(&pair.from).unwrap();
    fs::write(pair.from.join("config.toml"), "old").unwrap();
    crate::create_private_dir(&store).unwrap();
    let slot = crate::lock::try_acquire(&store, "symaira-layout")
        .unwrap()
        .unwrap();
    assert!(
        crate::lock::try_acquire(&store, "symaira-layout")
            .unwrap()
            .is_none()
    );
    let holder = pair.to.clone();
    let releaser = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(100));
        drop(slot);
        assert!(!holder.exists(), "the copy must wait for the lock");
    });
    assert!(matches!(
        ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap(),
        Outcome::Created { .. }
    ));
    releaser.join().unwrap();
    assert_eq!(fs::read(pair.to.join("config.toml")).unwrap(), b"old");
}
