//! N2b acceptance: one-time XDG layout migration, new-wins and doctor report.
#![deny(unsafe_code)]

mod support;

use std::fs;
use std::path::Path;

use support::{alias, run, scratch, sibling, unified};

fn command(root: &Path, binary: &Path, args: &[&str]) -> std::process::Command {
    let mut command = support::command(root, binary, args);
    command.env("SYMAIRA_CUTOVER_BACKUP", "on");
    command
}

fn paths(root: &Path, binary: &Path) -> serde_json::Value {
    let output = command(root, binary, &["config", "paths", "--json"])
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).unwrap()
}

fn assert_path(value: &serde_json::Value, expected: &Path) {
    assert_eq!(
        value.as_str(),
        Some(expected.to_string_lossy().as_ref()),
        "expected {}",
        expected.display()
    );
}

fn seed_old(root: &Path) {
    for (dir, file, body) in [
        ("config", "config.toml", "vault = '/old'\n"),
        ("data", "state.db", "old-state"),
    ] {
        let dir = root.join(dir).join("symdesk");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(file), body).unwrap();
    }
}

#[test]
fn fresh_run_copies_legacy_state_and_uses_the_unified_paths() {
    let root = scratch("layout-fresh");
    seed_old(&root);

    let report = paths(&root, &unified());
    assert_path(&report["config_dir"], &root.join("config/symaira"));
    assert_path(&report["data_dir"], &root.join("data/symaira"));
    // The cache is deliberately not migrated.
    assert_path(&report["cache_dir"], &root.join("cache/symdesk"));
    assert_eq!(
        fs::read_to_string(root.join("config/symaira/config.toml")).unwrap(),
        "vault = '/old'\n"
    );
    assert_eq!(
        fs::read_to_string(root.join("data/symaira/state.db")).unwrap(),
        "old-state"
    );
    assert_eq!(
        fs::read_to_string(root.join("config/symdesk/config.toml")).unwrap(),
        "vault = '/old'\n",
        "copy must never move"
    );
    let marker = root.join("state/symaira/cutover-backups/symaira-layout.json");
    assert!(marker.is_file(), "{}", marker.display());
    assert!(marker.to_string_lossy().contains("symaira-layout"));

    // A second run is a no-op even if the old file changed afterwards.
    fs::write(root.join("config/symdesk/config.toml"), "changed").unwrap();
    let _ = paths(&root, &unified());
    assert_eq!(
        fs::read_to_string(root.join("config/symaira/config.toml")).unwrap(),
        "vault = '/old'\n"
    );
}

#[test]
fn both_roots_exist_new_wins_and_doctor_reports_the_leftover() {
    let root = scratch("layout-both");
    seed_old(&root);
    let new_config = root.join("config/symaira");
    fs::create_dir_all(&new_config).unwrap();
    fs::write(new_config.join("config.toml"), "vault = '/new'\n").unwrap();

    let report = paths(&root, &unified());
    assert_path(&report["config_dir"], &new_config);
    assert_eq!(
        fs::read_to_string(new_config.join("config.toml")).unwrap(),
        "vault = '/new'\n"
    );
    let doctor = run(&root, &unified(), &["doctor"]);
    let stdout = String::from_utf8(doctor.stdout).unwrap();
    assert!(stdout.contains("legacy state"), "doctor stdout: {stdout}");
    assert!(
        stdout.contains(root.join("config/symdesk").to_string_lossy().as_ref()),
        "doctor stdout: {stdout}"
    );
}

#[test]
fn interrupted_copy_resumes_from_the_partial_tree() {
    let root = scratch("layout-resume");
    seed_old(&root);
    let partial = root.join("state/symaira/cutover-backups/.symaira-layout-resume.partial/config");
    fs::create_dir_all(&partial).unwrap();
    let source = root.join("config/symdesk/config.toml");
    let copied = partial.join("config.toml");
    fs::copy(&source, &copied).unwrap();
    let when = fs::metadata(&source).unwrap().modified().unwrap();
    fs::File::options()
        .write(true)
        .open(&copied)
        .unwrap()
        .set_times(fs::FileTimes::new().set_accessed(when).set_modified(when))
        .unwrap();

    let _ = paths(&root, &unified());
    assert_eq!(
        fs::read_to_string(root.join("config/symaira/config.toml")).unwrap(),
        "vault = '/old'\n"
    );
    assert!(
        root.join("state/symaira/cutover-backups/symaira-layout.json")
            .is_file()
    );
}

#[cfg(unix)]
#[test]
fn legacy_alias_uses_the_new_paths_too_but_the_test_binary_does_not() {
    let root = scratch("layout-alias");
    seed_old(&root);

    let desk = alias(&root, "symdesk");
    let alias_report = paths(&root, &desk);
    assert_path(&alias_report["config_dir"], &root.join("config/symaira"));
    assert!(root.join("config/symaira/config.toml").is_file());

    let other = scratch("layout-frozen");
    seed_old(&other);
    let frozen = paths(&other, &sibling("symdesk"));
    assert_path(&frozen["config_dir"], &other.join("config/symdesk"));
    assert!(!other.join("config/symaira").exists());
}
