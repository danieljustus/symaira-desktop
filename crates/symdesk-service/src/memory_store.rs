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
//!   It does not open the user's database with SQLite at all: it reads the
//!   files into a private snapshot and opens only that copy (see
//!   [`SNAPSHOT_MAX_BYTES`] and [`look`]).
//!   The real selection adds no refusal of its own: a database Brain's
//!   `Store::open` opens is opened. `tests/memory_status.rs` proves both
//!   against the real open.
//! * Writes use the crate's named entity API (`ensure_entity`,
//!   `relate_named`); Desktop never derives entity ids.
//! * Published facts go through `set_with_options`, which applies the store's
//!   own credential redaction to content and metadata.

use std::{
    cell::RefCell,
    collections::BTreeSet,
    env,
    fmt::Display,
    fs,
    io::{self, Read, Write},
    os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    rc::Rc,
    sync::{
        Arc, Mutex, PoisonError,
        atomic::{AtomicU64, Ordering},
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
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
    match symbrain_core::env_alias::var_os(GATEWAY_DATABASE_ENV).filter(|value| !value.is_empty()) {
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
        SchemaState::Newer(message)
        | SchemaState::Unreadable(message)
        | SchemaState::Unchecked(message) => Err(message),
        // A new database is created at the schema this build knows.
        SchemaState::Absent | SchemaState::Current | SchemaState::Older => Ok(()),
    }
}

/// What a look at the database file found.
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
    /// The look could not tell: the file's metadata failed, or the write-free
    /// look ([`Inspect::WriteFree`]) could not take or read its private
    /// snapshot (see [`SchemaCheck`]); the text says why. A memory command may
    /// still open the database.
    Unchecked(String),
}

/// How the write-free look got on, the machine-readable reason behind a
/// [`SchemaState`] (`schema_check` in `symdesk memory status --json`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SchemaCheck {
    /// A snapshot was taken and its schema was read (any state, including
    /// "not a database").
    Read,
    /// The database and its `-wal` together exceed [`SNAPSHOT_MAX_BYTES`]; no
    /// copy was made.
    TooLarge,
    /// The files changed while they were copied, twice in a row (a writer is
    /// busy); no consistent snapshot was obtained.
    ChangedDuringCheck,
    /// The database or its `-wal` could not be read (permissions, metadata).
    NotReadable,
    /// The snapshot could not be made or opened (no room or permission in the
    /// temp directory, a copy that SQLite cannot open).
    CopyUnreadable,
}

impl SchemaCheck {
    /// The `schema_check` spelling in `symdesk memory status --json`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Read => "read",
            Self::TooLarge => "too_large",
            Self::ChangedDuringCheck => "changed_during_check",
            Self::NotReadable => "not_readable",
            Self::CopyUnreadable => "copy_unreadable",
        }
    }
}

/// A [`SchemaState`] with how it was reached.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Look {
    /// What the look found.
    pub state: SchemaState,
    /// `None` for [`Inspect::ForOpen`] and for an absent file; for the
    /// write-free look the reason behind `state`.
    pub check: Option<SchemaCheck>,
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
    /// kind and opens the user's files with no SQLite connection (it reads
    /// them into a private snapshot, see [`look`]), and predicts, from the
    /// file system alone, whether Brain's open would meet a missing write
    /// permission.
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
    look(path, inspect).map(|look| look.state)
}

/// The schema of the database at `path`, and how it was read.
///
/// [`Inspect::ForOpen`] reads the original through a read-only SQLite
/// connection (the open that follows writes anyway).
///
/// [`Inspect::WriteFree`] never opens the original with SQLite: opening a
/// database, even read-only, can create `-wal`/`-shm`, take locks and update
/// read marks in a shared-memory mapping the process may already share with a
/// live store. Instead it
///
/// 1. stats the main file and any `-wal` (never `-shm`: SQLite rebuilds the
///    index from the log in the copy);
/// 2. refuses above [`SNAPSHOT_MAX_BYTES`] for both together (`too_large`);
/// 3. copies them with plain `O_RDONLY` reads (no lock, no mapping) into a
///    private `0700` directory created under the process temp directory
///    (`TMPDIR`), removed again on every path;
/// 4. stats the originals again: if anything changed (size, times, identity,
///    or the `-wal` appeared or vanished) it retries once, then reports
///    `changed_during_check`;
/// 5. opens only the copy, with an ordinary connection, and reads the
///    recorded migrations.
///
/// The originals are only read: nothing is created, locked, written, removed
/// or `chmod`ed next to them whatever files exist (their access times are the
/// one thing a read changes). A failure to read the originals is
/// `not_readable` (state `unreadable`); one to make or open the copy is
/// `copy_unreadable`. Both of those and `too_large` / `changed_during_check`
/// say what the look could not do, not that a command would fail.
///
/// # Errors
///
/// The file's metadata cannot be read (see [`exists`]).
pub fn look(path: &Path, inspect: Inspect) -> Result<Look, String> {
    if !exists(path)? {
        return Ok(Look {
            state: SchemaState::Absent,
            check: None,
        });
    }
    match inspect {
        Inspect::ForOpen => Ok(Look {
            state: look_at_original(path),
            check: None,
        }),
        Inspect::WriteFree => Ok(look_at_snapshot(path)),
    }
}

/// The recorded migrations judged against what this build knows.
fn judge(path: &Path, recorded: &[String]) -> SchemaState {
    let known = known_versions();
    if let Some(newer) = recorded.iter().find(|version| !known.contains(*version)) {
        return SchemaState::Newer(format!(
            "memory database {} was written by a newer symbrain (migration {newer} is unknown to this symdesk, which supports up to {}); the database was not modified. Upgrade symdesk, or use SYMDESK_MEMORY=process",
            path.display(),
            known.iter().next_back().map_or("none", String::as_str)
        ));
    }
    if known.iter().all(|version| recorded.contains(version)) {
        SchemaState::Current
    } else {
        SchemaState::Older
    }
}

/// [`Inspect::ForOpen`]: an ordinary read-only look at the original.
fn look_at_original(path: &Path) -> SchemaState {
    let recorded = match probe_connection(path, choose_probe(path))
        .and_then(|connection| recorded_versions(&connection))
    {
        Ok(recorded) => recorded,
        Err(error) => return SchemaState::Unreadable(inspect_failure(path, &error)),
    };
    judge(path, &recorded)
}

/// [`Inspect::WriteFree`]: the schema of a private snapshot (see [`look`]).
fn look_at_snapshot(path: &Path) -> Look {
    let hooks = ProbeHooks::current();
    let snapshot = match take_snapshot(path, &hooks) {
        Ok(snapshot) => snapshot,
        Err(failure) => return failure.into_look(path, &hooks),
    };
    let recorded =
        open_snapshot(&snapshot.database).and_then(|connection| recorded_versions(&connection));
    match recorded {
        Ok(recorded) => Look {
            state: judge(path, &recorded),
            check: Some(SchemaCheck::Read),
        },
        // The copy is a file that is not a database (the original is too).
        Err(error) if is_not_a_database(&error) => Look {
            state: SchemaState::Unreadable(inspect_failure(path, &error)),
            check: Some(SchemaCheck::Read),
        },
        Err(error) => Look {
            state: SchemaState::Unchecked(format!(
                "memory database {} could not be inspected: its private copy could not be opened ({error}); a memory command may still open it",
                path.display()
            )),
            check: Some(SchemaCheck::CopyUnreadable),
        },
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
    /// failure, not inspectable); the state's own text.
    pub state_error: Option<String>,
    /// How the write-free look got on (see [`SchemaCheck`]); `None` for the
    /// real selection and for a file that does not exist.
    pub check: Option<SchemaCheck>,
    /// Why the open is refused, `None` when it would proceed. For
    /// [`Inspect::ForOpen`] it is exactly what the real open refuses: the
    /// directory rule, a newer or unreadable schema, a metadata failure. For
    /// [`Inspect::WriteFree`] it is also a predicted missing write permission
    /// or an inspection that could not be done (conservative: a memory command
    /// may still open that database).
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
/// [`Inspect::WriteFree`] never writes and never opens the user's files with
/// SQLite: no database, directory, `-wal` or `-shm` file is created, changed or
/// removed, no mode is set and no lock is taken; the schema comes from a private
/// snapshot copy ([`look`]). It also predicts what the open would meet:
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
    let plan = |exists, state, state_error: Option<String>, check, refusal| OpenPlan {
        path: path.to_path_buf(),
        exists,
        state,
        state_error,
        check,
        refusal,
    };
    // A metadata failure is a failure to read, whichever look it was.
    let not_readable = (inspect == Inspect::WriteFree).then_some(SchemaCheck::NotReadable);
    match exists(path) {
        Err(error) => {
            return plan(
                None,
                "unchecked",
                Some(error.clone()),
                not_readable,
                Some(error),
            );
        }
        Ok(false) => return plan(Some(false), "absent", None, None, None),
        Ok(true) => {}
    }
    let (state, state_error, check) = match look(path, inspect) {
        Ok(Look {
            state: SchemaState::Absent,
            check,
        }) => ("absent", None, check),
        Ok(Look {
            state: SchemaState::Current,
            check,
        }) => ("current", None, check),
        Ok(Look {
            state: SchemaState::Older,
            check,
        }) => ("older", None, check),
        Ok(Look {
            state: SchemaState::Newer(message),
            check,
        }) => ("newer", Some(message), check),
        Ok(Look {
            state: SchemaState::Unreadable(message),
            check,
        }) => ("unreadable", Some(message), check),
        Ok(Look {
            state: SchemaState::Unchecked(message),
            check,
        }) => ("unchecked", Some(message), check),
        Err(message) => ("unchecked", Some(message), not_readable),
    };
    let mut refusal = check_directory(path).err().or_else(|| state_error.clone());
    if inspect == Inspect::WriteFree && refusal.is_none() {
        refusal = predicted_write_failure(path, state == "older").err();
    }
    plan(Some(true), state, state_error, check, refusal)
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

/// How the original is read for [`Inspect::ForOpen`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Probe {
    /// `immutable=1`: SQLite takes no locks and opens no `-wal`/`-shm`.
    Immutable,
    /// An ordinary read-only connection (the real open writes anyway).
    Plain,
}

/// Picks how the original is read for [`Inspect::ForOpen`]: `immutable` when no
/// `-wal`/`-shm` exists (exact, no WAL content can be missed), plain read-only
/// otherwise. The write-free look does not come here: it never opens the
/// original with SQLite ([`look`]).
fn choose_probe(path: &Path) -> Probe {
    let sibling_exists = |suffix: &str| {
        // An uninspectable sibling counts as present.
        sibling(path, suffix).try_exists().unwrap_or(true)
    };
    if sibling_exists("-wal") || sibling_exists("-shm") {
        Probe::Plain
    } else {
        Probe::Immutable
    }
}

/// `path` with `suffix` appended to the file name (`-wal`, `-shm`).
fn sibling(path: &Path, suffix: &str) -> PathBuf {
    let mut sibling = path.as_os_str().to_os_string();
    sibling.push(suffix);
    PathBuf::from(sibling)
}

/// A read-only connection that waits for a writer within [`BUSY_TIMEOUT`] and
/// does not checkpoint when it closes.
fn probe_connection(path: &Path, probe: Probe) -> rusqlite::Result<Connection> {
    let connection = match probe {
        Probe::Immutable => open_uri(path, "immutable=1")?,
        Probe::Plain => Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?,
    };
    connection.busy_timeout(BUSY_TIMEOUT)?;
    connection.set_db_config(DbConfig::SQLITE_DBCONFIG_NO_CKPT_ON_CLOSE, true)?;
    Ok(connection)
}

/// The most the write-free look copies: the database and its `-wal` together.
/// A memory database holds text and small vectors and is a few MiB in practice;
/// 512 MiB leaves room for years of use while bounding the temp space (the copy
/// is as large as the files) and the time the status takes. Above it the look
/// reports `too_large` and a memory command decides for itself.
pub const SNAPSHOT_MAX_BYTES: u64 = 512 * 1024 * 1024;

/// File name of the snapshot's database inside its private directory (the log
/// is `<name>-wal`).
const SNAPSHOT_NAME: &str = "memory.db";

/// Test seams of the write-free look: lower the size limit, choose where the
/// private directory goes, and observe (or act between) the steps of a
/// snapshot. Production code never sets them; [`with_probe_hooks`] scopes them
/// to the current thread.
#[doc(hidden)]
#[derive(Default)]
pub struct ProbeHooks {
    /// Replaces [`SNAPSHOT_MAX_BYTES`].
    pub max_bytes: Option<u64>,
    /// Replaces the process temp directory as the parent of the private one.
    pub temp_parent: Option<PathBuf>,
    /// Called at each [`Stage`] of a snapshot attempt.
    pub on_stage: Option<StageHook>,
}

/// What [`ProbeHooks::on_stage`] is.
#[doc(hidden)]
pub type StageHook = Box<dyn for<'a> Fn(Stage<'a>)>;

/// A point in one snapshot attempt where [`ProbeHooks::on_stage`] runs.
#[doc(hidden)]
#[derive(Clone, Copy, Debug)]
pub enum Stage<'a> {
    /// The originals have been measured and nothing has been opened or copied.
    Measured {
        /// 0 for the first attempt, 1 for the retry.
        attempt: u8,
    },
    /// Everything is copied; the originals are about to be measured again.
    Copied {
        /// 0 for the first attempt, 1 for the retry.
        attempt: u8,
        /// The private directory holding the copy.
        directory: &'a Path,
    },
}

thread_local! {
    static HOOKS: RefCell<Option<Rc<ProbeHooks>>> = const { RefCell::new(None) };
}

/// Runs `body` with `hooks` in force on this thread, then restores what was set
/// before (also when `body` panics).
#[doc(hidden)]
pub fn with_probe_hooks<R>(hooks: ProbeHooks, body: impl FnOnce() -> R) -> R {
    struct Restore(Option<Rc<ProbeHooks>>);
    impl Drop for Restore {
        fn drop(&mut self) {
            HOOKS.with(|slot| *slot.borrow_mut() = self.0.take());
        }
    }
    let previous = HOOKS.with(|slot| slot.borrow_mut().replace(Rc::new(hooks)));
    let _restore = Restore(previous);
    body()
}

impl ProbeHooks {
    fn current() -> Rc<Self> {
        HOOKS.with(|slot| slot.borrow().clone()).unwrap_or_default()
    }

    fn max_bytes(&self) -> u64 {
        self.max_bytes.unwrap_or(SNAPSHOT_MAX_BYTES)
    }

    fn temp_parent(&self) -> PathBuf {
        self.temp_parent.clone().unwrap_or_else(env::temp_dir)
    }

    fn at(&self, stage: Stage<'_>) {
        if let Some(hook) = &self.on_stage {
            hook(stage);
        }
    }
}

/// What identifies one state of a file: if any of it differs between two looks,
/// the file changed in between.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Stamp {
    len: u64,
    device: u64,
    inode: u64,
    modified: (i64, i64),
    changed: (i64, i64),
}

/// The state of the database and of its `-wal` (`None`: there is none).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct Stamps {
    main: Stamp,
    wal: Option<Stamp>,
}

impl Stamps {
    fn total(&self) -> u64 {
        self.main
            .len
            .saturating_add(self.wal.map_or(0, |wal| wal.len))
    }
}

/// Why no snapshot was obtained.
enum Failure {
    /// The original could not be read (permissions, not a regular file).
    Unreadable(io::Error),
    /// Main file plus log exceed the limit.
    TooLarge { bytes: u64, limit: u64 },
    /// The files kept changing while they were copied, or vanished.
    Changed,
    /// The private directory or the copy could not be made.
    Copy(String),
}

impl Failure {
    fn into_look(self, path: &Path, hooks: &ProbeHooks) -> Look {
        let unchecked = |message: String, check| Look {
            state: SchemaState::Unchecked(message),
            check: Some(check),
        };
        match self {
            Self::Unreadable(error) => Look {
                state: SchemaState::Unreadable(inspect_failure(path, &error)),
                check: Some(SchemaCheck::NotReadable),
            },
            Self::TooLarge { bytes, limit } => unchecked(
                format!(
                    "memory database {} and its -wal take {bytes} bytes, more than the {limit} bytes the status copies to look at them, so its schema was not read; a memory command may still open it",
                    path.display()
                ),
                SchemaCheck::TooLarge,
            ),
            Self::Changed => unchecked(
                format!(
                    "memory database {} was changing while it was inspected (a writer is busy), so its schema was not read; a memory command may still open it",
                    path.display()
                ),
                SchemaCheck::ChangedDuringCheck,
            ),
            Self::Copy(reason) => unchecked(
                format!(
                    "memory database {} could not be inspected: {reason} (temporary files go under {}); a memory command may still open it",
                    path.display(),
                    hooks.temp_parent().display()
                ),
                SchemaCheck::CopyUnreadable,
            ),
        }
    }
}

/// A private directory, removed with everything in it when dropped.
struct PrivateDir(PathBuf);

static PRIVATE_DIRS: AtomicU64 = AtomicU64::new(0);

impl PrivateDir {
    /// Creates `0700` `symdesk-memory-status-*` under `parent`. Creation is
    /// exclusive, so an existing name (or a planted symlink) is never reused.
    fn create(parent: &Path) -> io::Result<Self> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |elapsed| elapsed.as_nanos());
        for _ in 0..16 {
            let name = format!(
                "symdesk-memory-status-{}-{nanos}-{}",
                std::process::id(),
                PRIVATE_DIRS.fetch_add(1, Ordering::Relaxed)
            );
            let directory = parent.join(name);
            match fs::DirBuilder::new().mode(0o700).create(&directory) {
                Ok(()) => return Ok(Self(directory)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
        }
        Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "no unused name for a private directory",
        ))
    }
}

impl Drop for PrivateDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The private copy of a database and its log.
struct Snapshot {
    database: PathBuf,
    _directory: PrivateDir,
}

/// Measures the originals. A file that is gone counts as changed (its
/// existence was established a moment ago); anything else that cannot be
/// measured, or is not a regular file, is unreadable.
fn measure(path: &Path) -> Result<Stamps, Failure> {
    fn stamp(path: &Path) -> Result<Option<Stamp>, Failure> {
        let metadata = match fs::metadata(path) {
            Ok(metadata) => metadata,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(Failure::Unreadable(error)),
        };
        if !metadata.is_file() {
            return Err(Failure::Unreadable(io::Error::new(
                io::ErrorKind::InvalidInput,
                "not a regular file",
            )));
        }
        Ok(Some(Stamp {
            len: metadata.len(),
            device: metadata.dev(),
            inode: metadata.ino(),
            modified: (metadata.mtime(), metadata.mtime_nsec()),
            changed: (metadata.ctime(), metadata.ctime_nsec()),
        }))
    }
    Ok(Stamps {
        main: stamp(path)?.ok_or(Failure::Changed)?,
        wal: stamp(&sibling(path, "-wal"))?,
    })
}

/// Copies the first `len` bytes of `from` to a new `0600` file `to`, with plain
/// reads: no lock is taken and nothing is mapped. A file that has shrunk below
/// `len` or vanished is a change.
fn copy_bytes(from: &Path, to: &Path, len: u64) -> Result<(), Failure> {
    let mut source = match fs::File::open(from) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Err(Failure::Changed),
        Err(error) => return Err(Failure::Unreadable(error)),
    };
    let copy_error = |error: io::Error| Failure::Copy(format!("copying failed ({error})"));
    let mut target = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(to)
        .map_err(copy_error)?;
    let mut remaining = len;
    let mut buffer = vec![0_u8; 64 * 1024];
    while remaining > 0 {
        let want = usize::try_from(remaining).map_or(buffer.len(), |left| left.min(buffer.len()));
        let read = source.read(&mut buffer[..want]).map_err(copy_error)?;
        if read == 0 {
            return Err(Failure::Changed);
        }
        target.write_all(&buffer[..read]).map_err(copy_error)?;
        remaining -= read as u64;
    }
    target.flush().map_err(copy_error)
}

/// One attempt at a consistent snapshot of the database and its log.
fn copy_once(path: &Path, hooks: &ProbeHooks, attempt: u8) -> Result<Snapshot, Failure> {
    let before = measure(path)?;
    let limit = hooks.max_bytes();
    if before.total() > limit {
        return Err(Failure::TooLarge {
            bytes: before.total(),
            limit,
        });
    }
    hooks.at(Stage::Measured { attempt });
    let parent = hooks.temp_parent();
    let directory = PrivateDir::create(&parent).map_err(|error| {
        Failure::Copy(format!(
            "no private directory could be created in {} ({error})",
            parent.display()
        ))
    })?;
    let database = directory.0.join(SNAPSHOT_NAME);
    copy_bytes(path, &database, before.main.len)?;
    if let Some(wal) = before.wal {
        copy_bytes(&sibling(path, "-wal"), &sibling(&database, "-wal"), wal.len)?;
    }
    hooks.at(Stage::Copied {
        attempt,
        directory: &directory.0,
    });
    if measure(path)? != before {
        return Err(Failure::Changed);
    }
    Ok(Snapshot {
        database,
        _directory: directory,
    })
}

/// A consistent snapshot, from at most two attempts: the originals are
/// measured before and after the copy and a change in between (a writer
/// committing or checkpointing) discards the copy and tries once more.
fn take_snapshot(path: &Path, hooks: &ProbeHooks) -> Result<Snapshot, Failure> {
    match copy_once(path, hooks, 0) {
        Err(Failure::Changed) => copy_once(path, hooks, 1),
        other => other,
    }
}

/// An ordinary read-write connection on the private copy: SQLite may create
/// the copy's `-shm`, replay its log and checkpoint, all inside the private
/// directory.
fn open_snapshot(database: &Path) -> rusqlite::Result<Connection> {
    Connection::open_with_flags(
        database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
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

fn inspect_failure(path: &Path, error: &impl Display) -> String {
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
