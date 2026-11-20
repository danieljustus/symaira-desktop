//! Embedded memory backend (K1, plan P3): Brain's `symbrain-memory` in-process,
//! on the same database file the `symbrain` CLI and gateway use.
//!
//! * Opening refuses a database that records a schema migration this build
//!   does not know (a newer Brain wrote it). The linked crate would accept and
//!   migrate it, so the check runs before `Store::open`, on every selection,
//!   including a cached store.
//! * The store is opened on first selection, never at process start.
//! * Writes use the crate's named entity API (`ensure_entity`,
//!   `relate_named`); Desktop never derives entity ids.
//! * Published facts go through `set_with_options`, which applies the store's
//!   own credential redaction to content and metadata.

use std::{
    collections::BTreeSet,
    fmt::Display,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, PoisonError},
    time::{SystemTime, UNIX_EPOCH},
};

use rusqlite::{Connection, OpenFlags};
use serde_json::{Map, Value, json};
use symbrain_memory::{SetOptions, Store};

use crate::{
    memory::{CandidateMatch, MemoryEntity, MemoryNeighbors, MemoryRecord, MemoryRelation},
    memory_port::{MemoryPort, Provenance, match_candidates},
};

/// Actor recorded for entities and relations Desktop writes.
const ENTITY_ACTOR: &str = "desk";
/// Actor recorded for published facts (`created_by`).
const FACT_ACTOR: &str = "desk:meeting";
/// Kind of a published meeting fact. Brain's kinds are user, feedback, project
/// and reference; `set` requires one.
const FACT_KIND: &str = "project";
/// `metadata.source` of every fact Desktop writes.
const SOURCE: &str = "symdesk";
/// Type of an endpoint that a relation creates implicitly (the rule of the
/// store's own writers).
const IMPLICIT_TYPE: &str = "other";

/// The database the Brain CLI and gateway use for this user.
#[must_use]
pub fn default_database() -> PathBuf {
    symbrain_core::paths::resolve_memory_db_path_uncached(None)
}

type Slot = Option<(PathBuf, Arc<Store>)>;
static OPEN: Mutex<Slot> = Mutex::new(None);

/// Opens (or reuses) the store at `path` after the schema check.
///
/// # Errors
///
/// A database written by a newer schema, or a store that cannot be opened.
/// Nothing is written to a refused database.
pub fn open(path: &Path) -> Result<Arc<Store>, String> {
    check_schema(path)?;
    let mut slot = OPEN.lock().unwrap_or_else(PoisonError::into_inner);
    if let Some((cached, store)) = slot.as_ref()
        && cached.as_path() == path
    {
        return Ok(Arc::clone(store));
    }
    let store =
        Arc::new(Store::open(path).map_err(|error| {
            format!("failed to open memory database {}: {error}", path.display())
        })?);
    *slot = Some((path.to_path_buf(), Arc::clone(&store)));
    Ok(store)
}

fn check_schema(path: &Path) -> Result<(), String> {
    if !path.exists() {
        // A new database is created at the schema this build knows.
        return Ok(());
    }
    let known = known_versions()?;
    let connection = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|error| inspect_failure(path, &error))?;
    let recorded = recorded_versions(&connection).map_err(|error| inspect_failure(path, &error))?;
    match recorded.iter().find(|version| !known.contains(*version)) {
        None => Ok(()),
        Some(newer) => Err(format!(
            "memory database {} was written by a newer symbrain (migration {newer} is unknown to this symdesk, which supports up to {}); the database was not modified. Upgrade symdesk, or use SYMDESK_MEMORY=process",
            path.display(),
            known.iter().next_back().map_or("none", String::as_str)
        )),
    }
}

fn inspect_failure(path: &Path, error: &rusqlite::Error) -> String {
    format!(
        "failed to inspect memory database {}: {error}",
        path.display()
    )
}

fn recorded_versions(connection: &Connection) -> rusqlite::Result<Vec<String>> {
    let has_table: bool = connection.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='schema_migrations')",
        [],
        |row| row.get(0),
    )?;
    if !has_table {
        return Ok(Vec::new());
    }
    let mut statement =
        connection.prepare("SELECT version FROM schema_migrations ORDER BY version")?;
    statement
        .query_map([], |row| row.get::<_, String>(0))?
        .collect()
}

/// The migrations this linked crate writes. `schema::MIGRATIONS` is not public,
/// but a fresh store records every migration it knows, so one probe store in a
/// temporary directory yields the set. Computed once per process.
fn known_versions() -> Result<BTreeSet<String>, String> {
    static KNOWN: OnceLock<Result<BTreeSet<String>, String>> = OnceLock::new();
    KNOWN.get_or_init(probe_known_versions).clone()
}

fn probe_known_versions() -> Result<BTreeSet<String>, String> {
    let directory = std::env::temp_dir().join(format!(
        "symdesk-memory-schema-probe-{}-{}",
        std::process::id(),
        nanos()
    ));
    fs::create_dir_all(&directory).map_err(|error| fail(format!("schema probe: {error}")))?;
    let path = directory.join("probe.db");
    let result = (|| -> Result<BTreeSet<String>, String> {
        drop(Store::open(&path).map_err(|error| fail(format!("schema probe: {error}")))?);
        let connection = Connection::open_with_flags(
            &path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(|error| fail(format!("schema probe: {error}")))?;
        let versions = recorded_versions(&connection)
            .map_err(|error| fail(format!("schema probe: {error}")))?;
        Ok(versions.into_iter().collect())
    })();
    let _ = fs::remove_dir_all(&directory);
    result
}

fn nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |elapsed| elapsed.as_nanos())
}

fn fail(error: impl Display) -> String {
    format!("embedded memory: {error}")
}

fn text_field(value: &Value, field: &str) -> Result<String, String> {
    value
        .get(field)
        .and_then(Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| fail(format!("malformed entity row: {field} is missing")))
}

fn entity_from(value: &Value) -> Result<MemoryEntity, String> {
    let aliases = value.get("aliases").and_then(Value::as_array).map(|items| {
        items
            .iter()
            .filter_map(|item| item.as_str().map(str::to_owned))
            .collect()
    });
    Ok(MemoryEntity {
        id: text_field(value, "id")?,
        name: text_field(value, "name")?,
        kind: text_field(value, "type")?,
        aliases,
        description: text_field(value, "description")?,
    })
}

/// The embedded backend: one opened store, shared by every call of a process.
pub struct EmbeddedPort {
    store: Arc<Store>,
}

impl EmbeddedPort {
    #[must_use]
    pub fn new(store: Arc<Store>) -> Self {
        Self { store }
    }
}

impl MemoryPort for EmbeddedPort {
    fn backend(&self) -> &'static str {
        "embedded"
    }

    fn list_entities(&self) -> Result<Option<Vec<MemoryEntity>>, String> {
        let rows = self.store.entities().map_err(fail)?;
        rows.iter()
            .map(entity_from)
            .collect::<Result<Vec<_>, _>>()
            .map(Some)
    }

    fn get_neighbors(&self, name: &str) -> Result<MemoryNeighbors, String> {
        let start = self
            .store
            .entity_by_name(name)
            .map_err(fail)?
            .ok_or_else(|| fail(format!("entity {name:?} not found")))?;
        let start_id = text_field(&start, "id")?;
        let graph = self.store.graph_neighbors(name, 1).map_err(fail)?;
        let nodes = graph
            .get("nodes")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
            .iter()
            .map(entity_from)
            .collect::<Result<Vec<_>, _>>()?
            .into_iter()
            // The crate includes the start node; the process adapter does not.
            .filter(|node| node.id != start_id)
            .collect();
        let edges = graph
            .get("edges")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
            .iter()
            .map(|edge| {
                Ok(MemoryRelation {
                    from_entity_id: text_field(edge, "from_entity_id")?,
                    to_entity_id: text_field(edge, "to_entity_id")?,
                    relation_type: text_field(edge, "relation_type")?,
                })
            })
            .collect::<Result<Vec<_>, String>>()?;
        Ok(MemoryNeighbors {
            nodes: Some(nodes),
            edges: Some(edges),
        })
    }

    fn resolve_candidates(&self, label: &str) -> Result<Option<Vec<CandidateMatch>>, String> {
        let label = label.trim();
        if label.is_empty() {
            return Ok(None);
        }
        let entities = self.list_entities()?.unwrap_or_default();
        Ok(match_candidates(entities, label))
    }

    fn show_entity(&self, name: &str) -> Result<MemoryEntity, String> {
        let row = self
            .store
            .entity_by_name(name)
            .map_err(fail)?
            .ok_or_else(|| fail(format!("entity {name:?} not found")))?;
        entity_from(&row)
    }

    fn ensure_entity(&self, name: &str, entity_type: &str) -> Result<MemoryEntity, String> {
        let ensured = self
            .store
            .ensure_entity(name, entity_type, ENTITY_ACTOR)
            .map_err(fail)?;
        entity_from(&ensured.entity)
    }

    fn relate_entities(&self, from: &str, relation: &str, to: &str) -> Result<(), String> {
        // `relate_named` never creates an endpoint. The process path's relate
        // accepted missing endpoints, so ensure both first, as the store's own
        // writers create them.
        for endpoint in [from, to] {
            self.store
                .ensure_entity(endpoint, IMPLICIT_TYPE, ENTITY_ACTOR)
                .map_err(fail)?;
        }
        self.store
            .relate_named(from, relation, to, ENTITY_ACTOR)
            .map(|_| ())
            .map_err(fail)
    }

    fn set_memory(
        &self,
        value: &str,
        scope: &str,
        entities: &[String],
        provenance: Provenance<'_>,
    ) -> Result<MemoryRecord, String> {
        let mut metadata = Map::new();
        metadata.insert("source".to_owned(), json!(SOURCE));
        metadata.insert("source_ref".to_owned(), json!(provenance.source_ref));
        metadata.insert("fact_sha256".to_owned(), json!(provenance.fact_sha256));
        let options = SetOptions {
            actor: FACT_ACTOR.to_owned(),
            entities: entities.to_vec(),
            ..SetOptions::default()
        };
        let memory = self
            .store
            .set_with_options(value, scope, FACT_KIND, metadata, &options)
            .map_err(fail)?;
        let mut ids = Vec::new();
        for name in entities {
            if let Some(row) = self.store.entity_by_name(name).map_err(fail)? {
                ids.push(text_field(&row, "id")?);
            }
        }
        Ok(MemoryRecord {
            id: memory.id,
            content: memory.content,
            scope: memory.scope,
            entities: Some(ids),
        })
    }
}
