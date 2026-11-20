//! Drift guard: the `desk` universe pinned in `symbrain-policy` must equal what
//! Symaira Desktop's `symdesk mcp` lists. The check reads files only (the recorded
//! catalogs, the declared additions, the recorded port fixture and the sealed
//! desk universe fixture); it never builds Desktop.
//!
//! A Desktop catalog change fails here by design. The sealed fixture of group
//! `desk-universe-oracle` is never edited (oracle-freeze rule: new behaviour gets a
//! new group). The fix is: (1) add a NEW oracle group with its own fixture file
//! (copy the new universe into it, then seal it with `scripts/oracle-freeze`);
//! (2) update `DESK_TOOLS`/`DESK_TOOLS_READ` in `symbrain-policy`; (3) point
//! `DESK_UNIVERSE_GROUP` and `DESK_UNIVERSE_FIXTURE` below at the new group.
//! `sealed_desk_universe_group_is_the_pinned_fixture` fails if the constants and the
//! registry disagree.
//!
//! Known limit: read/write classes come from the recorded JSON catalogs and the
//! additions file. A Rust-side change in `symdesk` without a JSON change is not
//! caught here.

use std::collections::BTreeSet;
use std::fs;
use std::path::PathBuf;

use serde_json::Value;
use symbrain_policy::{DESK_TOOLS, DESK_TOOLS_READ};

/// Oracle-freeze group that seals the desk universe fixture read below.
const DESK_UNIVERSE_GROUP: &str = "desk-universe-oracle";
/// The sealed fixture of `DESK_UNIVERSE_GROUP`, relative to `brain/`.
const DESK_UNIVERSE_FIXTURE: &str = "rust/symbrain-policy/tests/fixtures/desk_universe.json";

/// `brain/rust/symbrain-policy` -> repository root (the Desktop checkout).
fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

fn read_json(relative: &str) -> Value {
    let path = repo_root().join(relative);
    let text = fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("parse {}: {error}", path.display()))
}

/// The gateway-side (exposed) name of a Desktop tool.
fn exposed(name: &str) -> String {
    if name == "vault_health" {
        "desk_vault_health".to_string()
    } else {
        name.to_string()
    }
}

fn names_of(array: &Value, key: &str) -> Vec<String> {
    array
        .as_array()
        .unwrap_or_else(|| panic!("expected an array for {key}"))
        .iter()
        .map(|tool| {
            tool["name"]
                .as_str()
                .unwrap_or_else(|| panic!("tool without name in {key}"))
                .to_string()
        })
        .collect()
}

fn string_set(array: &Value, key: &str) -> BTreeSet<String> {
    let names = array
        .as_array()
        .unwrap_or_else(|| panic!("expected an array for {key}"))
        .iter()
        .map(|name| {
            name.as_str()
                .unwrap_or_else(|| panic!("non-string entry in {key}"))
                .to_string()
        });
    set(names)
}

fn set(names: impl IntoIterator<Item = String>) -> BTreeSet<String> {
    let collected: Vec<String> = names.into_iter().collect();
    let unique: BTreeSet<String> = collected.iter().cloned().collect();
    assert_eq!(
        unique.len(),
        collected.len(),
        "duplicate names in a Desktop source"
    );
    unique
}

struct Sources {
    read_only: BTreeSet<String>,
    read_write: BTreeSet<String>,
    additions_read: BTreeSet<String>,
    additions_write: BTreeSet<String>,
}

fn load_sources() -> Sources {
    let read_only = read_json("crates/symdesk-cli/src/mcp/assets/tools-read-only.json");
    let read_write = read_json("crates/symdesk-cli/src/mcp/assets/tools-read-write.json");
    let additions = read_json("crates/symdesk-cli/src/mcp/assets/tools-additions.json");
    assert_eq!(additions["schema_version"], 1, "additions schema");

    let mut additions_read = Vec::new();
    let mut additions_write = Vec::new();
    for entry in additions["additions"].as_array().expect("additions array") {
        let name = entry["name"].as_str().expect("addition name").to_string();
        match entry["mode"].as_str().expect("addition mode") {
            "read-only" => additions_read.push(name),
            "write" => additions_write.push(name),
            other => panic!("unknown addition mode {other:?} for {name}"),
        }
    }
    Sources {
        read_only: set(names_of(&read_only["tools"], "read-only")),
        read_write: set(names_of(&read_write["tools"], "read-write")),
        additions_read: set(additions_read),
        additions_write: set(additions_write),
    }
}

#[test]
fn recorded_catalogs_are_nested_and_match_the_port_fixture() {
    let sources = load_sources();
    assert_eq!(
        sources.read_only.len(),
        29,
        "recorded read-only catalog size"
    );
    assert_eq!(
        sources.read_write.len(),
        57,
        "recorded read-write catalog size"
    );
    assert!(sources.read_only.is_subset(&sources.read_write));

    let port = read_json("testdata/port/mcp/symdesk-tools.json");
    let tools = port["tools"].as_array().expect("port tools");
    let port_names = set(names_of(&port["tools"], "port"));
    assert_eq!(
        port_names, sources.read_write,
        "port fixture names != read-write catalog"
    );
    let port_read_only: BTreeSet<String> = tools
        .iter()
        .filter(|tool| tool["read_only"] == true)
        .map(|tool| tool["name"].as_str().expect("name").to_string())
        .collect();
    assert_eq!(
        port_read_only, sources.read_only,
        "port fixture read_only != read-only catalog"
    );
}

#[test]
fn desk_read_class_matches_desktop_sources() {
    let sources = load_sources();
    let want: BTreeSet<String> = sources
        .read_only
        .iter()
        .chain(&sources.additions_read)
        .map(|name| exposed(name))
        .collect();
    let have: BTreeSet<String> = DESK_TOOLS_READ
        .iter()
        .map(|name| (*name).to_string())
        .collect();
    assert_eq!(
        have, want,
        "DESK_TOOLS_READ drifted from the Desktop read class"
    );
}

#[test]
fn desk_universe_matches_desktop_sources() {
    let sources = load_sources();
    let want: BTreeSet<String> = sources
        .read_write
        .iter()
        .chain(&sources.additions_read)
        .chain(&sources.additions_write)
        .map(|name| exposed(name))
        .collect();
    let have: BTreeSet<String> = DESK_TOOLS.iter().map(|name| (*name).to_string()).collect();
    assert_eq!(have.len(), DESK_TOOLS.len(), "DESK_TOOLS has duplicates");
    assert_eq!(have, want, "DESK_TOOLS drifted from the Desktop universe");
}

#[test]
fn sealed_desk_universe_group_is_the_pinned_fixture() {
    let registry = read_json("brain/scripts/oracle-freeze/registry.json");
    let group = registry["groups"]
        .as_array()
        .expect("registry groups")
        .iter()
        .find(|group| group["id"] == DESK_UNIVERSE_GROUP)
        .unwrap_or_else(|| panic!("registry has no group {DESK_UNIVERSE_GROUP}"));
    let fixtures: Vec<&str> = group["fixtures"]
        .as_array()
        .expect("group fixtures")
        .iter()
        .map(|fixture| fixture.as_str().expect("fixture path"))
        .collect();
    assert_eq!(
        fixtures,
        [DESK_UNIVERSE_FIXTURE],
        "the drift test must read the fixture of its sealed group"
    );
}

#[test]
fn sealed_desk_universe_fixture_matches_the_constants() {
    let path = repo_root().join("brain").join(DESK_UNIVERSE_FIXTURE);
    let text = fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
    let fixture: Value = serde_json::from_str(&text).expect("fixture parses");
    assert_eq!(fixture["schema_version"], 1);
    assert_eq!(fixture["alias"], "desk");
    let read = string_set(&fixture["read"], "read");
    let write = string_set(&fixture["write"], "write");
    let have_read: BTreeSet<String> = DESK_TOOLS_READ.iter().map(|n| (*n).to_string()).collect();
    let have_all: BTreeSet<String> = DESK_TOOLS.iter().map(|n| (*n).to_string()).collect();
    assert_eq!(read, have_read, "fixture read class != DESK_TOOLS_READ");
    assert_eq!(
        write,
        have_all.difference(&have_read).cloned().collect(),
        "fixture write class != universe minus read"
    );
    assert!(read.is_disjoint(&write));
}
