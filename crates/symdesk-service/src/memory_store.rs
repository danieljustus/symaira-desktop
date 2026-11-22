//! Embedded memory backend (K1, plan P3): Brain's `symbrain-memory` in-process,
//! on the same database file the `symbrain` CLI and gateway use.
//!
//! * The database is the one `symbrain mcp` opens: `SYMBRAIN_MEMORY_DB`, then
//!   Brain's memory path resolution (see [`default_database`]).
//! * Opening refuses a database that records a schema migration this build
//!   does not know (a newer Brain wrote it). The linked crate would accept and
//!   migrate it, so the check runs before `Store::open` and again after it, on
//!   every open, including a cached store. The schema check and the migrating
//!   open are not one transaction; see `docs/one-core/k1-memory.md` (Known limits).
//! * Reads never create the database. A missing file is an empty store for
//!   reads; the first write creates it. Selecting `auto` never creates it.
//!   Whether the file exists is decided by an error-preserving check
//!   ([`exists`]): a metadata or permission failure is an error, never an
//!   absent database. Residual race: Brain's `Store::open` has no
//!   non-creating mode, so the existence check and the open are not atomic; a
//!   file removed in between is created empty by that open. It sits beside the
//!   schema-check/open race (`docs/one-core/k1-memory.md` §11).
//! * [`plan_open`] is the write-free look at what opening an existing database
//!   would do (precondition check plus read-only schema state). The real
//!   selection and `symdesk memory status` both run it, so the status predicts
//!   the selection by construction; `tests/memory_status.rs` proves the
//!   prediction against the real open.
//! * Writes use the crate's named entity API (`ensure_entity`,
//!   `relate_named`); Desktop never derives entity ids.
//! * Published facts go through `set_with_options`, which applies the store's
//!   own credential redaction to content and metadata.

use std::{
    collections::BTreeSet,
    env,
    fmt::Display,
    fs,
    path::{Component, Path, PathBuf},
    sync::{Arc, Mutex, OnceLock, PoisonError},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use rusqlite::{Connection, OpenFlags};
use serde_json::{Map, Value, json};
use symbrain_memory::{SetOptions, Store};

use crate::{
    memory::{CandidateMatch, MemoryEntity, MemoryNeighbors, MemoryRecord, MemoryRelation},
    memory_port::{MemoryPort, Provenance, SchemaAction, match_candidates},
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
/// How long a connection waits for a lock held by another process. The same
/// value Brain's `Store::configure` uses for writes. `rusqlite` already sets 5 s
/// on every connection it opens; the probe sets it explicitly so the contract
/// does not depend on that default.
const BUSY_TIMEOUT: Duration = Duration::from_secs(5);
/// The environment variable `symbrain mcp` checks before its own resolution.
const GATEWAY_DATABASE_ENV: &str = "SYMBRAIN_MEMORY_DB";

/// The database the Brain gateway (`symbrain mcp`) opens for this user.
///
/// Mirrors `symbrain-gateway`: a non-empty `SYMBRAIN_MEMORY_DB` wins, otherwise
/// Brain's memory database resolution (`--db` is absent here; then the
/// configured `database.path`, `SYMBRAIN_MEMORY_DB_PATH`, and the data
/// directory). The configuration is loaded on every call, so a long-lived
/// `symdesk serve` or `symdesk mcp` follows config edits. The gateway caches its
/// configuration per process; the two agree for a process that does not change
/// its working directory or config. Project config (`.symmemory.toml`) is read
/// from the current working directory, as the gateway does.
#[must_use]
pub fn default_database() -> PathBuf {
    match env::var_os(GATEWAY_DATABASE_ENV).filter(|value| !value.is_empty()) {
        Some(path) => PathBuf::from(path),
        None => symbrain_core::paths::resolve_memory_db_path_uncached(None),
    }
}

type Slot = Option<(PathBuf, Arc<Store>)>;
static OPEN: Mutex<Slot> = Mutex::new(None);

/// Opens (or reuses) the store at `path`, creating the file when absent.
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
    // A newer Brain may have recorded its migration between the first check
    // and the open. The open cannot be undone, but the handle is refused and
    // not cached, so no later call uses it.
    check_schema(path)?;
    *slot = Some((path.to_path_buf(), Arc::clone(&store)));
    Ok(store)
}

/// Opens the store at `path` only when the file already exists. A missing file
/// is `Ok(None)`: nothing is created.
///
/// # Errors
///
/// As [`open`], for an existing database, and a metadata failure (see [`exists`]).
pub fn open_existing(path: &Path) -> Result<Option<Arc<Store>>, String> {
    if !exists(path)? {
        return Ok(None);
    }
    open(path).map(Some)
}

/// Whether the database file exists, keeping metadata failures.
///
/// `Path::exists` turns every metadata error (for example a parent directory
/// without search permission) into `false`, which would make an unreadable
/// database look like an empty one. `Ok(false)` here means the file is
/// genuinely absent.
///
/// # Errors
///
/// The metadata lookup failed for a reason other than the file being absent.
pub fn exists(path: &Path) -> Result<bool, String> {
    path.try_exists().map_err(|error| {
        format!(
            "failed to inspect memory database {}: {error}",
            path.display()
        )
    })
}

fn check_schema(path: &Path) -> Result<(), String> {
    match schema_state(path)? {
        SchemaState::Newer(message) | SchemaState::Unreadable(message) => Err(message),
        // A new database is created at the schema this build knows.
        SchemaState::Absent | SchemaState::Current | SchemaState::Older => Ok(()),
    }
}

/// What a read-only look at the database file found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SchemaState {
    /// No file (opening creates it at the schema this build knows).
    Absent,
    /// Every migration this build knows is recorded and no other.
    Current,
    /// Some known migration is not recorded (or none is): opening migrates the
    /// database forward.
    Older,
    /// A migration this build does not know is recorded (a newer Brain wrote
    /// it); the text is the refusal message. Opening is refused.
    Newer(String),
    /// The file could not be read as a store; the text names the failure.
    Unreadable(String),
}

/// Looks at the database at `path` without creating, migrating or writing it
/// (a read-only connection; [`check_schema`] is this plus the refusal).
///
/// # Errors
///
/// The file's metadata cannot be read (see [`exists`]), or the set of known
/// migrations cannot be computed.
pub fn schema_state(path: &Path) -> Result<SchemaState, String> {
    if !exists(path)? {
        return Ok(SchemaState::Absent);
    }
    let known = known_versions()?;
    let recorded =
        match probe_connection(path).and_then(|connection| recorded_versions(&connection)) {
            Ok(recorded) => recorded,
            Err(error) => return Ok(SchemaState::Unreadable(inspect_failure(path, &error))),
        };
    if let Some(newer) = recorded.iter().find(|version| !known.contains(*version)) {
        return Ok(SchemaState::Newer(format!(
            "memory database {} was written by a newer symbrain (migration {newer} is unknown to this symdesk, which supports up to {}); the database was not modified. Upgrade symdesk, or use SYMDESK_MEMORY=process",
            path.display(),
            known.iter().next_back().map_or("none", String::as_str)
        )));
    }
    if known.iter().all(|version| recorded.contains(version)) {
        Ok(SchemaState::Current)
    } else {
        Ok(SchemaState::Older)
    }
}

/// What [`plan_open`] found: the file as it is, and whether the open a memory
/// command performs would be refused.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OpenPlan {
    /// The inspected path.
    pub path: PathBuf,
    /// `None` when the metadata lookup failed (the path could not be inspected).
    pub exists: Option<bool>,
    /// `absent`, `current`, `older`, `newer`, `unreadable` or `unchecked`.
    pub state: &'static str,
    /// Why the file itself is unusable (newer schema, unreadable, metadata
    /// failure); the state's own failure text.
    pub state_error: Option<String>,
    /// Why the open is refused, `None` when it would proceed. It is
    /// `state_error` or the first failed precondition (symlinked directory,
    /// directory or file not writable).
    pub refusal: Option<String>,
}

impl OpenPlan {
    /// What opening does to the schema: migrate an older database, refuse, or
    /// leave it alone.
    #[must_use]
    pub fn action(&self) -> SchemaAction {
        if self.refusal.is_some() {
            SchemaAction::Refuse
        } else if self.state == "older" {
            SchemaAction::MigrateOnFirstUse
        } else {
            SchemaAction::None
        }
    }
}

/// The side-effect-free predicate behind both the real selection and
/// `symdesk memory status`: for the database at `path`, would the read/write
/// open a memory command performs proceed, and what would it do to the schema?
///
/// It creates, migrates, writes and `chmod`s nothing, and creates no WAL/SHM
/// file when the database has none (see [`probe_connection`]). The checks, in
/// the order Brain's `Store::open` meets them:
///
/// 1. the path can be inspected ([`exists`]); a missing file proceeds (reads
///    are empty, the first write creates it);
/// 2. no directory on the way is a symlink that Brain refuses (see
///    [`check_directory`]);
/// 3. the schema state: a newer or unreadable database is refused;
/// 4. the directory is writable (WAL setup creates `-wal`/`-shm` there);
/// 5. an older database also needs a writable file (the migration).
///
/// A current database in a read-only file is not refused: the open succeeds
/// and only sets the mode to `0600`.
///
/// The prediction is a snapshot: another process can change the file before
/// the next command runs.
#[must_use]
pub fn plan_open(path: &Path) -> OpenPlan {
    let plan = |exists, state, state_error: Option<String>, refusal| OpenPlan {
        path: path.to_path_buf(),
        exists,
        state,
        state_error,
        refusal,
    };
    match exists(path) {
        Err(error) => return plan(None, "unchecked", Some(error.clone()), Some(error)),
        Ok(false) => return plan(Some(false), "absent", None, None),
        Ok(true) => {}
    }
    let (state, state_error) = match schema_state(path) {
        Ok(SchemaState::Absent) => ("absent", None),
        Ok(SchemaState::Current) => ("current", None),
        Ok(SchemaState::Older) => ("older", None),
        Ok(SchemaState::Newer(message)) => ("newer", Some(message)),
        Ok(SchemaState::Unreadable(message)) => ("unreadable", Some(message)),
        Err(message) => ("unchecked", Some(message)),
    };
    let refusal = check_directory(path)
        .err()
        .or_else(|| state_error.clone())
        .or_else(|| check_writable(path, state == "older").err());
    plan(Some(true), state, state_error, refusal)
}

/// Brain's `SafeMkdirAll` walk without the creating: every directory on the way
/// to the database must be a real directory; a symlink is followed only when
/// root owns it (macOS `/var`, `/tmp`), any other is refused, as is a
/// non-directory. Brain's function is crate-private, so this is the one place
/// the rule is restated; `tests/memory_status.rs` checks it against the real
/// open.
fn check_directory(path: &Path) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;

    let directory = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let refuse = |at: &Path, what: &str| {
        format!(
            "memory database {}: its directory {} {what}; symdesk uses the same rule as Brain",
            path.display(),
            at.display()
        )
    };
    let absolute = if directory.is_absolute() {
        directory.to_path_buf()
    } else {
        env::current_dir()
            .map_err(|error| {
                format!(
                    "failed to inspect memory database {}: getcwd: {error}",
                    path.display()
                )
            })?
            .join(directory)
    };
    let mut current = PathBuf::from("/");
    for component in absolute.components() {
        match component {
            Component::Normal(name) => current.push(name),
            Component::ParentDir => {
                current.pop();
                continue;
            }
            _ => continue,
        }
        let metadata = match fs::symlink_metadata(&current) {
            Ok(metadata) => metadata,
            // A missing directory cannot hold an existing database; Brain
            // would create it, the existence check already ran.
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => {
                return Err(format!(
                    "failed to inspect memory database {}: {error}",
                    path.display()
                ));
            }
        };
        if metadata.file_type().is_symlink() {
            if metadata.uid() != 0 {
                return Err(refuse(&current, "is a symbolic link, which is refused"));
            }
            current = fs::canonicalize(&current).map_err(|error| {
                format!(
                    "failed to inspect memory database {}: {error}",
                    path.display()
                )
            })?;
        } else if !metadata.is_dir() {
            return Err(refuse(&current, "is not a directory"));
        }
    }
    Ok(())
}

/// The directory must accept the `-wal`/`-shm` files of WAL setup; an older
/// database also needs a writable file for its migration.
fn check_writable(path: &Path, needs_file: bool) -> Result<(), String> {
    use rustix::fs::{Access, access};

    let directory = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    if access(directory, Access::WRITE_OK | Access::EXEC_OK).is_err() {
        return Err(format!(
            "memory database {}: its directory {} is not writable, so the database cannot be opened",
            path.display(),
            directory.display()
        ));
    }
    if needs_file && access(path, Access::WRITE_OK).is_err() {
        return Err(format!(
            "memory database {} is read-only and needs a schema update, so it cannot be opened",
            path.display()
        ));
    }
    Ok(())
}

/// A read-only connection that waits for a writer within [`BUSY_TIMEOUT`].
///
/// A database that has no `-wal` or `-shm` file is opened `immutable`: SQLite
/// then takes no locks and creates no WAL files, so the look leaves the
/// directory untouched. That is exact because no WAL content can be missed.
/// When one of them exists the database is in use; a plain read-only
/// connection reads it consistently (and, like any reader, uses the existing
/// shared-memory file).
fn probe_connection(path: &Path) -> rusqlite::Result<Connection> {
    let connection = match immutable_uri(path) {
        Some(uri) => Connection::open_with_flags(
            uri,
            OpenFlags::SQLITE_OPEN_READ_ONLY
                | OpenFlags::SQLITE_OPEN_URI
                | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?,
        None => Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?,
    };
    connection.busy_timeout(BUSY_TIMEOUT)?;
    Ok(connection)
}

/// `file:<path>?immutable=1` when the database has no WAL sibling to miss.
fn immutable_uri(path: &Path) -> Option<String> {
    use std::os::unix::ffi::OsStrExt;

    for suffix in ["-wal", "-shm"] {
        let mut sibling = path.as_os_str().to_os_string();
        sibling.push(suffix);
        // An existing or uninspectable sibling means the plain connection.
        if Path::new(&sibling).try_exists().unwrap_or(true) {
            return None;
        }
    }
    let mut uri = String::from("file:");
    for &byte in path.as_os_str().as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'-' | b'_' | b'.' | b'~') {
            uri.push(char::from(byte));
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    uri.push_str("?immutable=1");
    Some(uri)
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
/// but a fresh store records every migration it knows, so one probe store yields
/// the set. The probe store lives in a private in-memory database (a shared-cache
/// URI, so a second connection can read it): nothing is written to disk, and
/// the set is computed once per process.
fn known_versions() -> Result<BTreeSet<String>, String> {
    static KNOWN: OnceLock<Result<BTreeSet<String>, String>> = OnceLock::new();
    KNOWN.get_or_init(probe_known_versions).clone()
}

fn probe_known_versions() -> Result<BTreeSet<String>, String> {
    let name = format!(
        "file:symdesk-known-migrations-{}-{}?mode=memory&cache=shared",
        std::process::id(),
        nanos()
    );
    // Held open: a shared-cache in-memory database lives while a connection does.
    let store =
        Store::open(Path::new(&name)).map_err(|error| fail(format!("schema probe: {error}")))?;
    let versions = Connection::open_with_flags(
        &name,
        OpenFlags::SQLITE_OPEN_READ_WRITE
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .and_then(|connection| recorded_versions(&connection))
    .map_err(|error| fail(format!("schema probe: {error}")));
    drop(store);
    Ok(versions?.into_iter().collect())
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

/// Where the embedded backend gets its store.
enum Source {
    /// A store already opened by the caller.
    Opened(Arc<Store>),
    /// A database path, opened on use. Reads of a missing file see an empty
    /// store and create nothing; writes create the file.
    Lazy(PathBuf),
}

/// The embedded backend.
pub struct EmbeddedPort {
    source: Source,
}

impl EmbeddedPort {
    /// A port over a store that is already open.
    #[must_use]
    pub fn new(store: Arc<Store>) -> Self {
        Self {
            source: Source::Opened(store),
        }
    }

    /// A port over the database at `path`, opened on first use. Creates nothing
    /// until a write.
    #[must_use]
    pub fn at(path: PathBuf) -> Self {
        Self {
            source: Source::Lazy(path),
        }
    }

    /// The store for a read: `None` when the database does not exist.
    fn reader(&self) -> Result<Option<Arc<Store>>, String> {
        match &self.source {
            Source::Opened(store) => Ok(Some(Arc::clone(store))),
            Source::Lazy(path) => open_existing(path),
        }
    }

    /// The store for a write, created when absent.
    fn writer(&self) -> Result<Arc<Store>, String> {
        match &self.source {
            Source::Opened(store) => Ok(Arc::clone(store)),
            Source::Lazy(path) => open(path),
        }
    }
}

impl MemoryPort for EmbeddedPort {
    fn backend(&self) -> &'static str {
        "embedded"
    }

    fn list_entities(&self) -> Result<Option<Vec<MemoryEntity>>, String> {
        let Some(store) = self.reader()? else {
            return Ok(Some(Vec::new()));
        };
        let rows = store.entities().map_err(fail)?;
        rows.iter()
            .map(entity_from)
            .collect::<Result<Vec<_>, _>>()
            .map(Some)
    }

    fn get_neighbors(&self, name: &str) -> Result<MemoryNeighbors, String> {
        let not_found = || fail(format!("entity {name:?} not found"));
        let store = self.reader()?.ok_or_else(not_found)?;
        let start = store
            .entity_by_name(name)
            .map_err(fail)?
            .ok_or_else(not_found)?;
        let start_id = text_field(&start, "id")?;
        let graph = store.graph_neighbors(name, 1).map_err(fail)?;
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
        let not_found = || fail(format!("entity {name:?} not found"));
        let store = self.reader()?.ok_or_else(not_found)?;
        let row = store
            .entity_by_name(name)
            .map_err(fail)?
            .ok_or_else(not_found)?;
        entity_from(&row)
    }

    fn ensure_entity(&self, name: &str, entity_type: &str) -> Result<MemoryEntity, String> {
        let ensured = self
            .writer()?
            .ensure_entity(name, entity_type, ENTITY_ACTOR)
            .map_err(fail)?;
        entity_from(&ensured.entity)
    }

    fn relate_entities(&self, from: &str, relation: &str, to: &str) -> Result<(), String> {
        let store = self.writer()?;
        // `relate_named` never creates an endpoint. The process path's relate
        // accepted missing endpoints, so ensure both first, as the store's own
        // writers create them.
        for endpoint in [from, to] {
            store
                .ensure_entity(endpoint, IMPLICIT_TYPE, ENTITY_ACTOR)
                .map_err(fail)?;
        }
        store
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
        let store = self.writer()?;
        let mut metadata = Map::new();
        metadata.insert("source".to_owned(), json!(SOURCE));
        metadata.insert("source_ref".to_owned(), json!(provenance.source_ref));
        let options = SetOptions {
            actor: FACT_ACTOR.to_owned(),
            entities: entities.to_vec(),
            ..SetOptions::default()
        };
        let memory = store
            .set_with_options(value, scope, FACT_KIND, metadata, &options)
            .map_err(fail)?;
        let mut ids = Vec::new();
        for name in entities {
            if let Some(row) = store.entity_by_name(name).map_err(fail)? {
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
