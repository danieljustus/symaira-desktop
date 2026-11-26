//! N2a acceptance: every recorded top-level command stays reachable.
#![deny(unsafe_code)]

mod support;
use std::path::PathBuf;
use support::{run, scratch, sibling, unified};

/// The recorded symdesk root tree plus the two declared additions (N1 §1).
const DESK: &[&str] = &[
    "asset",
    "backlinks",
    "dataset",
    "graph",
    "index",
    "ls",
    "note",
    "notebook",
    "props",
    "relations",
    "search",
    "sources",
    "tags",
    "vault",
    "views",
    "clip",
    "conflict",
    "consume",
    "docs",
    "duplicates",
    "export",
    "ingest",
    "paperless",
    "rules",
    "ai",
    "ai-config",
    "ask",
    "transform",
    "mcp",
    "perm",
    "serve",
    "worker",
    "config",
    "demo",
    "doctor",
    "events",
    "history",
    "mail",
    "meeting",
    "recipe",
    "restore",
    "retention",
    "sidecar",
    "trash",
    "room",
    "memory",
    "completion",
    "help",
    "version",
];

/// Every top-level command of Brain's dispatch (N1 §1).
const BRAIN: &[&str] = &[
    "help",
    "version",
    "config",
    "profile",
    "audit",
    "setup",
    "doctor",
    "install",
    "uninstall",
    "mcp",
    "serve",
    "usage",
    "init",
    "harness",
    "sync",
    "memory",
    "skills",
    "activity",
    "vault",
    "browse",
    "operate",
    "scope",
    "guard",
];

#[test]
fn every_desk_command_keeps_its_help_exit_code() {
    let root = scratch("desk-commands");
    let desk = sibling("symdesk");
    assert!(desk.exists(), "frozen test binary {}", desk.display());
    for command in DESK {
        let unified_output = run(&root, &unified(), &[command, "--help"]);
        let legacy = run(&root, &desk, &[command, "--help"]);
        assert_eq!(
            unified_output.status.code(),
            legacy.status.code(),
            "{command} --help exit"
        );
        assert_eq!(
            unified_output.stderr, legacy.stderr,
            "{command} --help stderr"
        );
        assert!(
            !String::from_utf8_lossy(&unified_output.stdout).contains("deprecated"),
            "{command} --help stdout notice"
        );
    }
}

#[test]
fn every_brain_command_is_reachable_under_agents() {
    let root = scratch("brain-commands");
    // The oracle binary compiles Brain's own `main.rs`; the thin release
    // binary only adds the one-time state cutover before the same call.
    let brain = PathBuf::from(env!("CARGO_BIN_EXE_symbrain-oracle"));
    for command in BRAIN {
        let unified_output = run(&root, &unified(), &["agents", command, "--help"]);
        let legacy = run(&root, &brain, &[command, "--help"]);
        assert_eq!(
            unified_output.status.code(),
            legacy.status.code(),
            "agents {command} --help exit"
        );
        assert_eq!(
            unified_output.stdout, legacy.stdout,
            "agents {command} --help stdout"
        );
        assert_eq!(
            unified_output.stderr, legacy.stderr,
            "agents {command} --help stderr"
        );
    }
}
