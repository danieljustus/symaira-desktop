//! Values-only differential of the 30 recorded `symmemory` calls in
//! `testdata/port/ai/compose-memory.json` against the embedded backend (plan
//! P3). Each recorded call runs against a fresh temp store seeded with the
//! pre-state the recording implies. Ids are not compared (the recording's ids
//! are not mutually consistent and the store issues UUIDs); argv is not
//! compared (there is no argv). Everything else the Desktop reads is compared.
//!
//! Every recorded call falls into exactly one class:
//! * `compared`: an `ok` recording; the embedded result must equal the
//!   recorded value after the normalisation below;
//! * `error`: the embedded call must fail where the recording failed;
//! * `tool-absent`: the recording says the tool was not installed. The
//!   embedded backend needs no tool, so it must return its `ok` twin's value;
//! * `skipped`: a failure of the external process (exit status, stderr,
//!   garbage output, deadline). The embedded backend has no process to fail;
//!   the process wording stays pinned by `compose_memory.rs`.
//!
//! Declared differences, normalised away:
//! * list order: the embedded listing is ordered by name, the recording's is
//!   the fake's canned order; compared as a set sorted by name;
//! * `aliases` null vs `[]`: the recording mixes both, the store stores `[]`;
//! * `EnsureEntity` on a new entity: the recording's canned `show` returns
//!   aliases and a description that the real `add` never writes; only name and
//!   type are compared;
//! * `SetMemory` entities: the recording returns fixed ids; content and scope
//!   are compared;
//! * `GetNeighbors` edges: compared as `from -[relation]-> to` triples by name.
//!   The recording's edge ids do not match its node list, so the expected
//!   triples are the seeded graph (see `seeded_edges`), and the recorded edge
//!   count must match them;
//! * `RelateEntities` on missing endpoints: the recording's fake creates
//!   nothing; the embedded relate creates missing endpoints as `other` (the
//!   implicit-creation rule of the store's own writers). Only success is
//!   compared.
#![cfg(all(unix, feature = "embedded-memory"))]

use std::{
    fs,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

use rusqlite::{Connection, params};
use serde_json::{Value, json};
use symbrain_memory::Store;
use symdesk_service::{
    memory::{CandidateMatch, MemoryEntity, MemoryNeighbors, MemoryRelation},
    memory_port::{MemoryPort, Provenance},
    memory_store::{self, EmbeddedPort},
};

const FIXTURE: &str = include_str!("../../../testdata/port/ai/compose-memory.json");

/// One seeded entity.
struct Seed {
    name: &'static str,
    kind: &'static str,
    aliases: &'static [&'static str],
    description: &'static str,
}

/// The listing the recording's `ListEntities` returns. `ADA` is seeded before
/// the alias `ada` exists, so the store does not resolve it to Ada Lovelace.
const LIST: &[Seed] = &[
    Seed {
        name: "ADA",
        kind: "other",
        aliases: &[],
        description: "",
    },
    Seed {
        name: "Ada Lovelace",
        kind: "person",
        aliases: &["Countess", "ada"],
        description: "d1",
    },
    Seed {
        name: "Babbage",
        kind: "person",
        aliases: &["Ada Lovelace"],
        description: "d3",
    },
];

/// The entity the recording's `ShowEntity`/`EnsureEntity` find for `Ann`.
const ANN: &[Seed] = &[Seed {
    name: "Ann",
    kind: "person",
    aliases: &["x"],
    description: "shown",
}];

fn scratch(index: usize) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-memory-differential-{index}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// Creates each entity through the store's own API, then sets the columns the
/// API does not expose (description, alias JSON, alias rows), as the store's
/// own tests do.
fn seed(store: &Store, database: &Path, entities: &[Seed]) {
    let connection = Connection::open(database).expect("seed connection");
    for entity in entities {
        let ensured = store
            .ensure_entity(entity.name, entity.kind, "differential")
            .expect("seed ensure");
        assert_eq!(
            ensured.entity["name"], entity.name,
            "seeding {} must not resolve to another entity",
            entity.name
        );
        let id = ensured.entity["id"].as_str().expect("id").to_owned();
        let aliases = serde_json::to_string(&entity.aliases).expect("aliases json");
        connection
            .execute(
                "UPDATE entities SET aliases=?1, description=?2 WHERE id=?3",
                params![aliases, entity.description, id],
            )
            .expect("seed columns");
        for alias in entity.aliases {
            connection
                .execute(
                    "INSERT INTO entities_aliases(entity_id,alias) VALUES(?1,?2)",
                    params![id, alias],
                )
                .expect("seed alias");
        }
    }
}

/// The pre-state each recorded call implies, applied through the port.
fn prepare(index: usize, port: &EmbeddedPort, store: &Store, database: &Path) {
    match index {
        // The recording's canned listing (its `ok`, `missing` twin and the
        // neighbour/candidate calls all read the same three entities).
        0 | 4 | 10..=15 => seed(store, database, LIST),
        // The recording lists nothing.
        1 => {}
        // The recorded neighbours of Ada Lovelace: one edge to Babbage.
        6 => {
            seed(store, database, LIST);
            port.relate_entities("Ada Lovelace", "worked_with", "Babbage")
                .expect("seed edge");
        }
        // The recording answers for any name; `--odd name` is a real entity.
        7 => {
            seed(store, database, LIST);
            store
                .ensure_entity("--odd name", "other", "differential")
                .expect("seed odd name");
            port.relate_entities("--odd name", "worked_with", "Babbage")
                .expect("seed odd edge");
        }
        // `ShowEntity`/`EnsureEntity` where the recording's `Ann` exists.
        17 | 19 => seed(store, database, ANN),
        _ => {}
    }
}

fn entity_name_type(value: &Value) -> Value {
    json!({ "name": value["name"], "type": value["type"] })
}

fn full_entity(value: &Value) -> Value {
    let mut aliases: Vec<String> = value["aliases"]
        .as_array()
        .map(|items| {
            items
                .iter()
                .filter_map(|item| item.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default();
    aliases.sort();
    json!({
        "name": value["name"],
        "type": value["type"],
        "aliases": aliases,
        "description": value["description"],
    })
}

fn sorted_by_name(mut items: Vec<Value>) -> Value {
    items.sort_by_key(|item| item["name"].as_str().unwrap_or_default().to_lowercase());
    json!(items)
}

/// Entity id to name, for the endpoints of an edge.
fn names_by_id(store: &Store) -> std::collections::BTreeMap<String, String> {
    store
        .entities()
        .expect("list entities")
        .iter()
        .filter_map(|row| {
            Some((
                row["id"].as_str()?.to_owned(),
                row["name"].as_str()?.to_owned(),
            ))
        })
        .collect()
}

/// `from -[relation]-> to` by name. An id missing from the listing is shown
/// as `?id`, so a dangling endpoint cannot match an expectation.
fn triple(names: &std::collections::BTreeMap<String, String>, edge: &MemoryRelation) -> String {
    let name = |id: &str| names.get(id).cloned().unwrap_or_else(|| format!("?{id}"));
    format!(
        "{} -[{}]-> {}",
        name(&edge.from_entity_id),
        edge.relation_type,
        name(&edge.to_entity_id)
    )
}

/// The seeded edges of the recorded `GetNeighbors` calls with an `ok` result
/// (calls 6 and 7; the seed is `prepare`).
fn seeded_edges(index: usize) -> Vec<String> {
    match index {
        6 => vec!["Ada Lovelace -[worked_with]-> Babbage".to_owned()],
        7 => vec!["--odd name -[worked_with]-> Babbage".to_owned()],
        other => panic!("no seeded edges for recorded call {other}"),
    }
}

fn neighbours(nodes: Vec<Value>, edges: Vec<String>) -> Value {
    let mut nodes: Vec<Value> = nodes.iter().map(entity_name_type).collect();
    nodes.sort_by_key(|node| node["name"].as_str().unwrap_or_default().to_owned());
    let mut edges = edges;
    edges.sort();
    json!({ "nodes": nodes, "edges": edges })
}

/// Runs one recorded operation through the port, normalised.
fn observe(
    port: &dyn MemoryPort,
    store: &Store,
    function: &str,
    args: &[String],
) -> Result<Value, String> {
    match function {
        "ListEntities" => port.list_entities().map(|listed| {
            let rows = listed
                .unwrap_or_default()
                .iter()
                .map(|entity| full_entity(&entity_json(entity)))
                .collect();
            sorted_by_name(rows)
        }),
        "GetNeighbors" => port.get_neighbors(&args[0]).map(|found: MemoryNeighbors| {
            let nodes = found
                .nodes
                .unwrap_or_default()
                .iter()
                .map(entity_json)
                .collect();
            let names = names_by_id(store);
            let edges = found
                .edges
                .unwrap_or_default()
                .iter()
                .map(|edge| triple(&names, edge))
                .collect();
            neighbours(nodes, edges)
        }),
        "ResolveCandidates" => port.resolve_candidates(&args[0]).map(|found| match found {
            None => Value::Null,
            Some(matches) => json!(matches.iter().map(candidate).collect::<Vec<_>>()),
        }),
        "ShowEntity" => port
            .show_entity(&args[0])
            .map(|entity| entity_name_type(&entity_json(&entity))),
        "EnsureEntity" => port
            .ensure_entity(&args[0], &args[1])
            .map(|entity| entity_name_type(&entity_json(&entity))),
        "RelateEntities" => port
            .relate_entities(&args[0], &args[1], &args[2])
            .map(|()| Value::Null),
        "SetMemory" => port
            .set_memory(
                &args[0],
                &args[1],
                &args[2..],
                Provenance {
                    source_ref: "meetings/differential.md",
                },
            )
            .map(|record| json!({ "content": record.content, "scope": record.scope })),
        other => panic!("unknown recorded function {other}"),
    }
}

fn entity_json(entity: &MemoryEntity) -> Value {
    json!({
        "name": entity.name,
        "type": entity.kind,
        "aliases": entity.aliases.clone().unwrap_or_default(),
        "description": entity.description,
    })
}

fn candidate(found: &CandidateMatch) -> Value {
    json!({ "name": found.entity.name, "match_reason": found.match_reason })
}

/// The recorded value, normalised the way [`observe`] normalises a result.
fn expected(function: &str, index: usize, recorded: &Value) -> Value {
    match function {
        "ListEntities" => sorted_by_name(
            recorded
                .as_array()
                .cloned()
                .unwrap_or_default()
                .iter()
                .map(full_entity)
                .collect(),
        ),
        "GetNeighbors" => {
            let seeded = seeded_edges(index);
            let recorded_edges = recorded["edges"].as_array().map_or(0, Vec::len);
            assert_eq!(
                recorded_edges,
                seeded.len(),
                "recorded call {index}: edge count"
            );
            neighbours(
                recorded["nodes"].as_array().cloned().unwrap_or_default(),
                seeded,
            )
        }
        "ResolveCandidates" => match recorded.as_array() {
            None => Value::Null,
            Some(matches) => json!(
                matches
                    .iter()
                    .map(|found| json!({
                        "name": found["entity"]["name"],
                        "match_reason": found["match_reason"],
                    }))
                    .collect::<Vec<_>>()
            ),
        },
        "ShowEntity" | "EnsureEntity" => entity_name_type(recorded),
        "RelateEntities" => Value::Null,
        "SetMemory" => json!({ "content": recorded["content"], "scope": recorded["scope"] }),
        other => panic!("unknown recorded function {other}"),
    }
}

#[derive(Clone, Copy)]
enum Class {
    /// Compare with the recording's own `ok` value.
    Compare,
    /// The embedded call must fail.
    ErrorPresent,
    /// Tool absent in the recording: compare with the twin's `ok` value.
    ToolAbsent(usize),
    /// External-process failure: no embedded analogue.
    Skip(&'static str),
}

fn classify(index: usize) -> Class {
    match index {
        2 | 8 | 28 => Class::Skip("garbage tool output (decode of external process output)"),
        3 | 9 | 16 | 22 | 24 | 29 => Class::Skip("tool exit status (external process failure)"),
        5 => Class::Skip("tool deadline kill (external process)"),
        4 => Class::ToolAbsent(0),
        25 => Class::ToolAbsent(23),
        10 | 18 => Class::ErrorPresent,
        _ => Class::Compare,
    }
}

#[test]
fn the_thirty_recorded_calls_agree_with_the_embedded_store() {
    let fixture: Value = serde_json::from_str(FIXTURE).expect("fixture json");
    let calls = fixture["calls"].as_array().expect("calls array");
    assert_eq!(calls.len(), 30, "the recording has 30 calls");

    let (mut compared, mut errors, mut absent) = (0_usize, 0_usize, 0_usize);
    let mut skipped: Vec<String> = Vec::new();
    let mut failures: Vec<String> = Vec::new();

    for (index, call) in calls.iter().enumerate() {
        let function = call["fn"].as_str().expect("fn");
        let args: Vec<String> = call["args"]
            .as_array()
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| item.as_str().map(str::to_owned))
                    .collect()
            })
            .unwrap_or_default();
        let recorded_value = |at: usize| -> Value {
            let text = calls[at]["value"].as_str().unwrap_or_default();
            if text.is_empty() {
                Value::Null
            } else {
                serde_json::from_str(text).expect("recorded value is JSON")
            }
        };
        let recorded_error = call["error"].as_str().unwrap_or_default();

        let class = classify(index);
        if let Class::Skip(reason) = class {
            skipped.push(format!("#{index} {function}: {reason}"));
            continue;
        }
        if let Class::Compare = class {
            assert!(
                recorded_error.is_empty(),
                "#{index} is an ok recording but has an error"
            );
        }

        let dir = scratch(index);
        let database = dir.join("memory.db");
        let store = memory_store::open(&database).expect("open temp store");
        let port = EmbeddedPort::new(store.clone());
        prepare(index, &port, &store, &database);
        let observed = observe(&port, &store, function, &args);

        match class {
            Class::Compare => {
                compared += 1;
                let want = expected(function, index, &recorded_value(index));
                match observed {
                    Ok(got) if got == want => {}
                    other => failures.push(format!(
                        "#{index} {function} {args:?}: want {want}, got {other:?}"
                    )),
                }
            }
            Class::ErrorPresent => {
                errors += 1;
                if observed.is_ok() {
                    failures.push(format!(
                        "#{index} {function} {args:?}: recorded error `{recorded_error}`, embedded succeeded"
                    ));
                }
            }
            Class::ToolAbsent(twin) => {
                absent += 1;
                let want = expected(function, twin, &recorded_value(twin));
                match observed {
                    Ok(got) if got == want => {}
                    other => failures.push(format!(
                        "#{index} {function} {args:?} (tool absent): want twin #{twin} {want}, got {other:?}"
                    )),
                }
            }
            Class::Skip(_) => unreachable!("skipped above"),
        }
        drop(port);
        drop(store);
        let _ = fs::remove_dir_all(&dir);
    }

    assert_eq!(
        compared + errors + absent + skipped.len(),
        30,
        "every recorded call is classified"
    );
    assert_eq!(
        skipped.len(),
        10,
        "external-process failures:\n{}",
        skipped.join("\n")
    );
    assert!(
        failures.is_empty(),
        "{} of {} compared calls disagree:\n{}",
        failures.len(),
        compared + errors + absent,
        failures.join("\n")
    );
    // The counts are the honest accounting, pinned so a silent change shows.
    assert_eq!((compared, errors, absent, skipped.len()), (16, 2, 2, 10));
}
