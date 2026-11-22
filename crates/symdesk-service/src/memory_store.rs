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
//! * [`plan_open`] looks at an existing database before it is opened. The real
//!   selection (`Inspect::ForOpen`) and `symdesk memory status`
//!   (`Inspect::WriteFree`) run the same routine, so they agree on whether the
//!   file exists, on Brain's directory rule (Brain's own
//!   [`symbrain_memory::check_database_directory`], not a restatement), and on
//!   the schema refusals. The status look additionally never writes anything
//!   and predicts the write preconditions of Brain's open (see [`plan_open`]).
//!   The real selection adds no refusal of its own: a database Brain's
//!   `Store::open` opens is opened. `tests/memory_status.rs` proves both
//!   against the real open.
//! * Writes use the crate's named entity API (`ensure_entity`,
//!   `relate_named`); Desktop never derives entity ids.
//! * Published facts go through `set_with_options`, which applies the store's
//!   own credential redaction to content and metadata.

use std::{
    collections::BTreeSet,
    env,
    fmt::Display,
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, PoisonError},
    time::Duration,
};

use rusqlite::{Connection, OpenFlags, config::DbConfig};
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
/// Every store [`open`] has handed out that some caller may still hold, by path
/// (the slot above caches only the latest). Weak: it must not keep one alive.
static HELD: Mutex<Vec<(PathBuf, std::sync::Weak<Store>)>> = Mutex::new(Vec::new());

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
    HELD.lock()
        .unwrap_or_else(PoisonError::into_inner)
        .push((path.to_path_buf(), Arc::downgrade(&store)));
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
        SchemaState::Newer(message)
        | SchemaState::Unreadable(message)
        | SchemaState::Unchecked(message) => Err(message),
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
    /// The write-free look ([`Inspect::WriteFree`]) could not read the schema
    /// without writing: nothing was opened and the text says why. Never
    /// produced for [`Inspect::ForOpen`].
    Unchecked(String),
}

/// How a database is looked at before it is opened.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Inspect {
    /// The look the real selection takes. The open that follows writes (WAL
    /// files, migration, mode), so the schema is read with an ordinary
    /// read-only connection, and no refusal is added beyond those Brain's own
    /// open makes: whatever Brain's `Store::open` opens, the selection opens.
    ForOpen,
    /// The look behind `symdesk memory status`: it performs no write of any
    /// kind (see [`probe_connection`]) and predicts, from the file system
    /// alone, whether Brain's open would meet a missing write permission.
    WriteFree,
}

/// Looks at the database at `path` without creating, migrating or writing it
/// as [`Inspect::ForOpen`] does (a read-only connection; [`check_schema`] is
/// this plus the refusal).
///
/// # Errors
///
/// The file's metadata cannot be read (see [`exists`]).
pub fn schema_state(path: &Path) -> Result<SchemaState, String> {
    schema_state_for(path, Inspect::ForOpen)
}

/// [`schema_state`] for either kind of look.
///
/// # Errors
///
/// As [`schema_state`].
pub fn schema_state_for(path: &Path, inspect: Inspect) -> Result<SchemaState, String> {
    if !exists(path)? {
        return Ok(SchemaState::Absent);
    }
    let known = known_versions();
    let probe = match choose_probe(path, inspect) {
        Ok(probe) => probe,
        Err(reason) => return Ok(SchemaState::Unchecked(reason)),
    };
    let recorded = match probe_connection(path, probe)
        .and_then(|connection| recorded_versions(&connection))
    {
        Ok(recorded) => recorded,
        // A database that only the write-free look cannot read (the shared
        // memory it needs is missing, recovery would have to write) is not a
        // damaged one; only a file that is not a database is unreadable.
        Err(error) if probe == Probe::ReadonlyShm && !is_not_a_database(&error) => {
            return Ok(SchemaState::Unchecked(format!(
                "memory database {} cannot be inspected without writing ({error}); nothing was opened",
                path.display()
            )));
        }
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

/// SQLite said the file is not a database (or is damaged), as opposed to a
/// failure of the look itself.
fn is_not_a_database(error: &rusqlite::Error) -> bool {
    matches!(
        error,
        rusqlite::Error::SqliteFailure(failure, _)
            if matches!(
                failure.code,
                rusqlite::ErrorCode::NotADatabase | rusqlite::ErrorCode::DatabaseCorrupt
            )
    )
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
    /// failure, not inspectable without writing); the state's own text.
    pub state_error: Option<String>,
    /// Why the open is refused, `None` when it would proceed. For
    /// [`Inspect::ForOpen`] it is exactly what the real open refuses: the
    /// directory rule, a newer or unreadable schema, a metadata failure. For
    /// [`Inspect::WriteFree`] it is also a predicted missing write permission
    /// or an inspection that could not be done without writing.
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

/// The routine behind both the real selection and `symdesk memory status`: for
/// the database at `path`, would the read/write open a memory command performs
/// proceed, and what would it do to the schema?
///
/// Both kinds of look do the same first steps, in the order Brain's
/// `Store::open` meets them:
///
/// 1. the path can be inspected ([`exists`]); a missing file proceeds (reads
///    are empty, the first write creates it);
/// 2. the directory rule is Brain's own
///    ([`symbrain_memory::check_database_directory`]: Go-style path cleaning,
///    logical `PWD`, a non-root symlink or non-directory is refused);
/// 3. the schema state: a newer or unreadable database is refused.
///
/// [`Inspect::ForOpen`] stops there: the selection adds no refusal Brain's open
/// does not make (an existing current database whose `-wal`/`-shm` files are
/// writable opens even in a read-only directory), and a failure the open itself
/// hits is the open's own error.
///
/// [`Inspect::WriteFree`] never writes: no database, directory, `-wal` or `-shm`
/// file is created, changed or removed, and no mode is set ([`probe_connection`]
/// gives the proof per file state). It also predicts what the open would meet:
///
/// 4. the directory must be writable (WAL setup creates `-wal`/`-shm` there),
///    unless the database is already in WAL mode and both siblings exist (and
///    are readable; SQLite reads through read-only siblings);
/// 5. an older database also needs a writable file and writable siblings (the
///    migration writes through them).
///
/// Steps 4 and 5 are predictions from permissions and the file header, checked
/// against Brain's real `Store::open` for the fixtures in
/// `tests/memory_status.rs`; combinations those do not cover (a file owned by
/// another user, special file systems) are not modelled.
///
/// A current database in a read-only file is not refused: the open succeeds
/// and only sets the mode to `0600`.
///
/// The prediction is a snapshot: another process can change the file before
/// the next command runs.
#[must_use]
pub fn plan_open(path: &Path, inspect: Inspect) -> OpenPlan {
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
    let (state, state_error) = match schema_state_for(path, inspect) {
        Ok(SchemaState::Absent) => ("absent", None),
        Ok(SchemaState::Current) => ("current", None),
        Ok(SchemaState::Older) => ("older", None),
        Ok(SchemaState::Newer(message)) => ("newer", Some(message)),
        Ok(SchemaState::Unreadable(message)) => ("unreadable", Some(message)),
        Ok(SchemaState::Unchecked(message)) | Err(message) => ("unchecked", Some(message)),
    };
    let mut refusal = check_directory(path).err().or_else(|| state_error.clone());
    if inspect == Inspect::WriteFree && refusal.is_none() {
        refusal = predicted_write_failure(path, state == "older").err();
    }
    plan(Some(true), state, state_error, refusal)
}

/// Brain's own directory rule for the database at `path`, with the text the
/// real open reports for it (the open's wrapper plus the store's
/// `failed to open memory database` prefix).
fn check_directory(path: &Path) -> Result<(), String> {
    symbrain_memory::check_database_directory(path).map_err(|error| {
        format!(
            "failed to open memory database {}: failed to open sqlite database: failed to create database directory: {error}",
            path.display()
        )
    })
}

/// What Brain's open would need to write, judged without writing: the
/// directory (WAL setup creates `-wal`/`-shm` there) unless the WAL files
/// already exist, and the file itself plus those WAL files when an older schema
/// must be migrated.
fn predicted_write_failure(path: &Path, needs_write: bool) -> Result<(), String> {
    use rustix::fs::{Access, access};

    let directory = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    if access(directory, Access::WRITE_OK | Access::EXEC_OK).is_err()
        && !wal_files_already_usable(path, needs_write)
    {
        return Err(format!(
            "memory database {}: its directory {} is not writable and the database has no existing -wal and -shm files (writable ones when it needs a schema update), so the database cannot be opened",
            path.display(),
            directory.display()
        ));
    }
    if needs_write && access(path, Access::WRITE_OK).is_err() {
        return Err(format!(
            "memory database {} is read-only and needs a schema update, so it cannot be opened",
            path.display()
        ));
    }
    Ok(())
}

/// Whether Brain's open can do its WAL setup although the directory accepts no
/// new file: the database is in WAL mode (file-format version bytes 18 and 19 of
/// the header are both 2) and `-wal` and `-shm` both exist and are readable,
/// and writable too when `writable` (a migration writes through them). SQLite
/// opens read-only siblings read-only and reads through them; a write is what
/// fails, so only the migration needs the write permission.
fn wal_files_already_usable(path: &Path, writable: bool) -> bool {
    use rustix::fs::{Access, access};
    use std::io::Read;

    let mut header = [0_u8; 20];
    let in_wal_mode = fs::File::open(path)
        .and_then(|mut file| file.read_exact(&mut header))
        .is_ok()
        && header[18] == 2
        && header[19] == 2;
    let needed = if writable {
        Access::READ_OK | Access::WRITE_OK
    } else {
        Access::READ_OK
    };
    in_wal_mode
        && ["-wal", "-shm"].iter().all(|suffix| {
            let mut sibling = path.as_os_str().to_os_string();
            sibling.push(suffix);
            access(Path::new(&sibling), needed).is_ok()
        })
}

/// How the schema is read.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Probe {
    /// `immutable=1`: SQLite takes no locks and opens no `-wal`/`-shm`.
    Immutable,
    /// Read-only with `readonly_shm=1`: the `-shm` file is only ever opened
    /// read-only, never created or written.
    ReadonlyShm,
    /// An ordinary read-only connection (the real open writes anyway).
    Plain,
}

/// Picks how to read the schema of the existing file at `path`.
///
/// [`Inspect::ForOpen`]: `immutable` when no `-wal`/`-shm` exists (exact, no
/// WAL content can be missed), plain read-only otherwise.
///
/// [`Inspect::WriteFree`], from the bundled SQLite 3.54.1 source
/// (`libsqlite3-sys` `sqlite3.c`):
///
/// * `-wal` absent (the `-shm` may exist): `immutable=1`. With it SQLite does
///   not support WAL (`sqlite3PagerWalSupported` is false under `noLock`), so
///   it opens neither file. A plain read-only connection must not be used:
///   `sqlite3WalOpen` opens the log with `READWRITE|CREATE` whatever the
///   connection's flags, so it would create the missing `-wal`.
/// * `-wal` present: `readonly_shm=1`. `unixOpenSharedMemory` then skips its
///   `O_RDWR|O_CREAT` open and only tries `O_RDONLY`, so no `-shm` is created;
///   a missing `-shm` is a `CANTOPEN` error, reported as unchecked. The reader
///   maps the `-shm` read-only and never updates a read mark
///   (`walTryBeginRead` checks `WAL_SHM_RDONLY`); without a live writer the
///   wal-index is rebuilt in heap memory (`bShmUnreliable`). Closing does not
///   checkpoint: a read-only connection cannot take the exclusive lock
///   `sqlite3WalClose` needs, and [`probe_connection`] also sets
///   `SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE`. Two cases are not opened at all: an
///   empty database file with a `-wal` (SQLite deletes such a `-wal`,
///   `pagerOpenWalIfPresent`), and a database this process already holds open
///   through [`open`] (SQLite shares one `-shm` mapping per process and file, so
///   `readonly_shm` would not apply and the read marks would be updated).
fn choose_probe(path: &Path, inspect: Inspect) -> Result<Probe, String> {
    let sibling_exists = |suffix: &str| {
        let mut sibling = path.as_os_str().to_os_string();
        sibling.push(suffix);
        // An uninspectable sibling counts as present.
        Path::new(&sibling).try_exists().unwrap_or(true)
    };
    let (wal, shm) = (sibling_exists("-wal"), sibling_exists("-shm"));
    match inspect {
        Inspect::ForOpen if !wal && !shm => Ok(Probe::Immutable),
        Inspect::ForOpen => Ok(Probe::Plain),
        Inspect::WriteFree if !wal => Ok(Probe::Immutable),
        Inspect::WriteFree => {
            if held_by_this_process(path) {
                return Err(format!(
                    "memory database {} cannot be inspected without writing: this process holds it open, and a second connection would share that handle's shared memory and update its read marks; nothing was opened",
                    path.display()
                ));
            }
            if !fs::metadata(path).is_ok_and(|metadata| metadata.len() > 0) {
                return Err(format!(
                    "memory database {} is empty but has a -wal file; reading it could delete that file, so nothing was opened",
                    path.display()
                ));
            }
            Ok(Probe::ReadonlyShm)
        }
    }
}

/// Whether [`open`] has this very database open in this process. SQLite shares
/// one shared-memory mapping between the connections of a process, so a probe
/// next to such a handle would use that read-write mapping (and update its read
/// marks) whatever `readonly_shm` says.
fn held_by_this_process(path: &Path) -> bool {
    let mut held = HELD.lock().unwrap_or_else(PoisonError::into_inner);
    held.retain(|(_, store)| store.strong_count() > 0);
    held.iter()
        .any(|(held_path, _)| held_path.as_path() == path)
}

/// A read-only connection that waits for a writer within [`BUSY_TIMEOUT`] and
/// does not checkpoint when it closes.
fn probe_connection(path: &Path, probe: Probe) -> rusqlite::Result<Connection> {
    let connection = match probe {
        Probe::Immutable => open_uri(path, "immutable=1")?,
        Probe::ReadonlyShm => open_uri(path, "mode=ro&readonly_shm=1")?,
        Probe::Plain => Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?,
    };
    connection.busy_timeout(BUSY_TIMEOUT)?;
    connection.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
    Ok(connection)
}

/// `file:<path>?<query>`, read-only, the path percent-encoded byte for byte.
fn open_uri(path: &Path, query: &str) -> rusqlite::Result<Connection> {
    use std::os::unix::ffi::OsStrExt;

    let mut uri = String::from("file:");
    for &byte in path.as_os_str().as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'-' | b'_' | b'.' | b'~') {
            uri.push(char::from(byte));
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    uri.push('?');
    uri.push_str(query);
    Connection::open_with_flags(
        uri,
        OpenFlags::SQLITE_OPEN_READ_ONLY
            | OpenFlags::SQLITE_OPEN_URI
            | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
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

/// The migrations this linked crate writes: Brain's own list
/// (`symbrain_memory::known_migrations`, the set a fresh store records). Nothing
/// is opened or written to compute it, and it does not depend on the working
/// directory (a scratch store opened through Brain's `Store::open` would walk
/// it, and be refused below a user-owned symlink).
fn known_versions() -> BTreeSet<String> {
    symbrain_memory::known_migrations()
        .iter()
        .map(|version| (*version).to_owned())
        .collect()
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
