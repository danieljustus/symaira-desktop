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
        store
            .join(".symaira-layout-resume.partial/manifest.json")
            .is_file()
    );
}

#[test]
fn a_live_lock_holder_defers_the_copy() {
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

    assert_eq!(
        ensure("symaira-layout", std::slice::from_ref(&pair), &store).unwrap(),
        Outcome::InProgress
    );
    assert!(!pair.to.exists());
    drop(slot);
    assert!(matches!(
        ensure("symaira-layout", &[pair], &store).unwrap(),
        Outcome::Created { .. }
    ));
}
