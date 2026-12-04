//! Hermetic process helpers for the unified CLI's acceptance tests.
#![allow(dead_code)]

use std::{
    fs,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
    time::{SystemTime, UNIX_EPOCH},
};

pub fn scratch(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let root = std::env::temp_dir().join(format!("symaira-{label}-{}-{nanos}", std::process::id()));
    for dir in [
        "home",
        "config",
        "data",
        "cache",
        "state",
        "tmp",
        "empty-path",
        "aliases",
    ] {
        fs::create_dir_all(root.join(dir)).unwrap();
    }
    root
}

pub fn unified() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_symaira"))
}

/// Test binaries of the frozen CLIs live next to this test binary's parent.
pub fn sibling(name: &str) -> PathBuf {
    let exe = std::env::current_exe().unwrap();
    // Cargo sets CARGO_TARGET_TMPDIR (`<target>/tmp`) for every integration test; its
    // parent is the target root with the classic layout (`<profile>/deps/`) and with
    // the build-dir layout of Rust 1.100 (`<profile>/build/<pkg>/<hash>/...`). Final
    // artifacts stay in `<target>/<profile>/`. (CACHEDIR.TAG is no marker: Cargo only
    // writes it into a target directory it creates itself, not a pre-created CI cache.)
    let target = Path::new(env!("CARGO_TARGET_TMPDIR"))
        .parent()
        .expect("cargo target directory");
    exe.ancestors()
        .find(|dir| dir.parent() == Some(target))
        .expect("cargo profile directory")
        .join(name)
}

pub fn command(root: &Path, binary: &Path, args: &[&str]) -> Command {
    let mut command = Command::new(binary);
    command
        .env_clear()
        .env("HOME", root.join("home"))
        .env("USERPROFILE", root.join("home"))
        .env("XDG_CONFIG_HOME", root.join("config"))
        .env("XDG_DATA_HOME", root.join("data"))
        .env("XDG_CACHE_HOME", root.join("cache"))
        .env("XDG_STATE_HOME", root.join("state"))
        .env("TMPDIR", root.join("tmp"))
        .env("PATH", root.join("empty-path"))
        .env("SYMAIRA_PRE_RUST_BACKUP", "off")
        .env("SYMAIRA_MEMORY", "process")
        .env("TZ", "UTC")
        .env("LANG", "C")
        .env("LC_ALL", "C")
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .args(args);
    command
}

pub fn run(root: &Path, binary: &Path, args: &[&str]) -> Output {
    command(root, binary, args).output().unwrap()
}

#[cfg(unix)]
pub fn alias(root: &Path, name: &str) -> PathBuf {
    let path = root.join("aliases").join(name);
    std::os::unix::fs::symlink(unified(), &path).unwrap();
    path
}

pub fn notice(old: &str, replacement: &str) -> String {
    format!(
        "symaira: \"{old}\" is deprecated and will be removed in the next release; use {replacement}.\n"
    )
}

/// Initialize request whose response carries the MCP server name.
pub fn initialize() -> String {
    r#"{"jsonrpc":"2.0","id":"init","method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"n2a-test","version":"1"}}}
"#
    .to_owned()
}

/// Minimal Brain gateway profile: no managed servers, no network access.
pub fn brain_profile(root: &Path) -> PathBuf {
    let path = root.join("agents.toml");
    fs::write(&path, "[profile]\nname = \"n2a\"\n").unwrap();
    path
}
