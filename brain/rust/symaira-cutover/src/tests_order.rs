//! Canary: backup manifests are byte-identical with and without `serde_json/preserve_order`
//! (this crate is linked by `browse` without it and by the joined workspace with it).

use std::fs;

use super::{MANIFEST, Outcome, Root, ensure};

fn assert_in_order(text: &str, keys: &[&str]) {
    let mut at = 0;
    for key in keys {
        let found = text[at..]
            .find(&format!("\"{key}\":"))
            .unwrap_or_else(|| panic!("{key} missing or out of order in {text}"));
        at += found + key.len();
    }
}

#[test]
fn marker_and_manifest_keys_are_alphabetical() {
    let base = tempfile::tempdir().unwrap();
    let state = base.path().join("state/app");
    fs::create_dir_all(&state).unwrap();
    fs::write(state.join("file.txt"), b"data").unwrap();
    let store = base.path().join("store");
    let roots = [Root {
        label: "state",
        path: state,
    }];
    let Outcome::Created { dir, .. } = ensure("canary", &roots, &store).unwrap() else {
        panic!("backup not created");
    };

    let marker = fs::read_to_string(store.join("canary.json")).unwrap();
    assert_in_order(
        &marker,
        &[
            "app",
            "backup",
            "bytes",
            "created_at",
            "files",
            "schema",
            "state",
        ],
    );

    let manifest = fs::read_to_string(dir.join(MANIFEST)).unwrap();
    assert_in_order(
        &manifest,
        &["app", "created_at", "entries", "restore", "roots", "schema"],
    );
    // Each entry is built key by key and then extended (`mode`, `sha256`, `size`).
    assert_in_order(
        &manifest,
        &[
            "kind", "label", "mode", "path", "path_hex", "sha256", "size",
        ],
    );
}
