//! The memory port (K1, plan P3): one trait over the two memory backends.
//!
//! * [`ProcessPort`] wraps the frozen `memory.rs` adapter, which shells out to
//!   the retired `symmemory` binary. Its argv, error wording and deadlines are
//!   pinned by `testdata/port/ai/compose-memory.json` and stay byte-identical.
//! * `EmbeddedPort` (cargo feature `embedded-memory`, `memory_store.rs`) calls
//!   Brain's `symbrain-memory` in-process on the database file that the
//!   `symbrain` CLI and gateway share.
//!
//! Selection is `SYMDESK_MEMORY=process|embedded|auto`. The default is `auto`
//! (plan P4): the embedded store only when the Brain memory database already
//! exists, else the `symmemory` process when installed, else "memory
//! unavailable". `auto` never creates a database and never fails a command that
//! works without memory. [`status_at`] (`symdesk memory status`) reports what
//! that selection would pick on the next command, without performing it: both
//! run one selection routine around `memory_store::plan_open`. The real
//! selection looks like the open it is about to make and refuses exactly what
//! Brain's open refuses; the status look never writes and predicts the write
//! permissions Brain's open needs (see `memory_store::Inspect`). Status stops
//! before the open itself, so it never migrates, `chmod`s or creates anything.

use std::path::PathBuf;

use serde::Serialize;
use symdesk_core::{compose::Resolver, compose_probe::ToolCache};

use crate::memory::{self, CandidateMatch, MemoryEntity, MemoryNeighbors, MemoryRecord};

/// Environment variable that selects the memory backend.
pub const ENV: &str = "SYMDESK_MEMORY";

/// Whether this build carries the embedded backend.
pub const EMBEDDED_COMPILED: bool = cfg!(feature = "embedded-memory");

/// The process backend's unavailability text (frozen by the meeting fixtures).
pub const PROCESS_UNAVAILABLE: &str = "symmemory not found on PATH";

#[cfg(not(feature = "embedded-memory"))]
const EMBEDDED_NOT_COMPILED: &str = "SYMDESK_MEMORY=embedded needs a symdesk built with the `embedded-memory` cargo feature; use SYMDESK_MEMORY=process";

/// The configured backend.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode {
    /// Shell out to `symmemory`.
    Process,
    /// Use the linked Brain memory library; fail when it cannot be used.
    Embedded,
    /// Embedded when an existing database opens, otherwise process (never
    /// creates a database; see [`select_at`]). The default.
    Auto,
}

impl Mode {
    /// The `SYMDESK_MEMORY` spelling of the mode.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Process => "process",
            Self::Embedded => "embedded",
            Self::Auto => "auto",
        }
    }
}

/// Parses a `SYMDESK_MEMORY` value; an unset or empty value is `auto`.
///
/// # Errors
///
/// Any value other than `process`, `embedded` or `auto` after trimming.
pub fn parse_mode(value: Option<&str>) -> Result<Mode, String> {
    match value.map(str::trim) {
        None | Some("" | "auto") => Ok(Mode::Auto),
        Some("process") => Ok(Mode::Process),
        Some("embedded") => Ok(Mode::Embedded),
        Some(other) => Err(format!(
            "invalid {ENV} value {other:?}: expected process, embedded or auto"
        )),
    }
}

/// Reads [`ENV`] from the process environment.
///
/// # Errors
///
/// A value that is not valid Unicode or not one of the three modes.
pub fn mode_from_env() -> Result<Mode, String> {
    match symdesk_core::env_alias::var(ENV) {
        Ok(value) => parse_mode(Some(&value)),
        Err(std::env::VarError::NotPresent) => Ok(Mode::Auto),
        Err(std::env::VarError::NotUnicode(_)) => {
            Err(format!("invalid {ENV} value: not valid UTF-8"))
        }
    }
}

/// Provenance of a published fact. The process adapter has no place to record
/// it and ignores it; the embedded backend stores it as memory metadata.
///
/// No hash of the fact is stored: the note ledger keeps the only one, and a
/// plain sha256 of a short fact can be guessed.
#[derive(Clone, Copy, Debug)]
pub struct Provenance<'a> {
    /// The vault-relative note the fact was published from.
    pub source_ref: &'a str,
}

/// One memory backend with the operations Desktop uses.
pub trait MemoryPort {
    /// `"process"` or `"embedded"`.
    fn backend(&self) -> &'static str;

    /// See [`memory::list_entities`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn list_entities(&self) -> Result<Option<Vec<MemoryEntity>>, String>;

    /// See [`memory::get_neighbors`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn get_neighbors(&self, name: &str) -> Result<MemoryNeighbors, String>;

    /// See [`memory::resolve_candidates`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn resolve_candidates(&self, label: &str) -> Result<Option<Vec<CandidateMatch>>, String>;

    /// See [`memory::show_entity`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn show_entity(&self, name: &str) -> Result<MemoryEntity, String>;

    /// See [`memory::ensure_entity`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn ensure_entity(&self, name: &str, entity_type: &str) -> Result<MemoryEntity, String>;

    /// See [`memory::relate_entities`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn relate_entities(&self, from: &str, relation: &str, to: &str) -> Result<(), String>;

    /// See [`memory::set_memory`].
    ///
    /// # Errors
    ///
    /// The backend's failure text.
    fn set_memory(
        &self,
        value: &str,
        scope: &str,
        entities: &[String],
        provenance: Provenance<'_>,
    ) -> Result<MemoryRecord, String>;
}

/// The frozen process adapter behind the trait; no behaviour of its own.
pub struct ProcessPort {
    resolver: Resolver,
}

impl ProcessPort {
    #[must_use]
    pub fn new(resolver: Resolver) -> Self {
        Self { resolver }
    }
}

impl MemoryPort for ProcessPort {
    fn backend(&self) -> &'static str {
        "process"
    }

    fn list_entities(&self) -> Result<Option<Vec<MemoryEntity>>, String> {
        let resolve = |name: &str| self.resolver.resolve(name);
        memory::list_entities(&resolve)
    }

    fn get_neighbors(&self, name: &str) -> Result<MemoryNeighbors, String> {
        let resolve = |tool: &str| self.resolver.resolve(tool);
        memory::get_neighbors(&resolve, name)
    }

    fn resolve_candidates(&self, label: &str) -> Result<Option<Vec<CandidateMatch>>, String> {
        let resolve = |name: &str| self.resolver.resolve(name);
        memory::resolve_candidates(&resolve, label)
    }

    fn show_entity(&self, name: &str) -> Result<MemoryEntity, String> {
        let resolve = |tool: &str| self.resolver.resolve(tool);
        memory::show_entity(&resolve, name)
    }

    fn ensure_entity(&self, name: &str, entity_type: &str) -> Result<MemoryEntity, String> {
        let resolve = |tool: &str| self.resolver.resolve(tool);
        memory::ensure_entity(&resolve, name, entity_type)
    }

    fn relate_entities(&self, from: &str, relation: &str, to: &str) -> Result<(), String> {
        let resolve = |tool: &str| self.resolver.resolve(tool);
        memory::relate_entities(&resolve, from, relation, to)
    }

    fn set_memory(
        &self,
        value: &str,
        scope: &str,
        entities: &[String],
        _provenance: Provenance<'_>,
    ) -> Result<MemoryRecord, String> {
        let resolve = |tool: &str| self.resolver.resolve(tool);
        memory::set_memory(&resolve, value, scope, entities)
    }
}

/// Outcome of [`select`]: a usable backend, or the reason none is.
pub enum Selected {
    Port(Box<dyn MemoryPort>),
    /// Memory cannot be served now; the text is user-facing.
    Unavailable(String),
}

/// Selects the backend for `mode` at the default database location.
///
/// # Errors
///
/// `embedded` when the feature is compiled out or the database is refused.
pub fn select(mode: Mode, resolver: Resolver) -> Result<Selected, String> {
    select_at(mode, resolver, None)
}

/// [`select`] with an explicit database path. `None` resolves the location the
/// `symbrain` CLI and gateway use.
///
/// Selecting the embedded backend validates an existing database (Brain's
/// directory rule and the schema check of `memory_store::plan_open`, then the
/// migrating open) but never creates one: reads of a missing database are
/// empty, and the first write creates it. It refuses nothing that Brain's own
/// open does not refuse: whether the open can write (directory, WAL files,
/// file) is decided by that open.
///
/// `auto` uses the embedded store only when the database file already exists
/// (checked without coercing metadata errors to "absent"; such an error is an
/// embedded failure and falls back with its reason). It never creates a
/// database; without one it is the process backend, or unavailable when no
/// `symmemory` is installed.
///
/// # Errors
///
/// `embedded` when the feature is compiled out, an existing database is refused
/// or cannot be opened, or its location cannot be inspected.
pub fn select_at(
    mode: Mode,
    resolver: Resolver,
    database: Option<PathBuf>,
) -> Result<Selected, String> {
    select_detailed(mode, resolver, database).selected
}

/// What one selection decided, with the embedded failure that the fallback
/// hides from [`Selected`].
pub struct Selection {
    /// The outcome commands act on.
    pub selected: Result<Selected, String>,
    /// Why the embedded backend was not used for an existing or inspected
    /// database (refused schema, failed open, metadata failure), whether or not
    /// `auto` then fell back to another backend. `None` when it was not tried
    /// or did not fail.
    pub embedded_error: Option<String>,
    /// What the embedded open does, or would do, to the schema.
    pub schema_action: SchemaAction,
    /// The database file as the selection found it (inspected for the
    /// embedded backend, and for a prediction in every mode).
    pub database: DatabaseView,
}

/// What the next open of the embedded database does to its schema.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SchemaAction {
    /// Nothing is changed (absent, current, or not opened at all).
    None,
    /// The first memory command migrates an older database forward.
    MigrateOnFirstUse,
    /// The open is refused; the database is not touched.
    Refuse,
}

impl SchemaAction {
    /// The `schema_action` spelling in `symdesk memory status --json`.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::MigrateOnFirstUse => "migrate_on_first_use",
            Self::Refuse => "refuse",
        }
    }
}

/// The database file as one selection found it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DatabaseView {
    /// The resolved path; `None` when this build has no embedded backend.
    pub path: Option<String>,
    /// `None` when the file could not be inspected.
    pub exists: Option<bool>,
    /// `not_compiled`, `unchecked`, `absent`, `current`, `older`, `newer` or
    /// `unreadable`.
    pub state: &'static str,
    /// Why the file itself is unusable (newer schema, unreadable file,
    /// metadata failure).
    pub error: Option<String>,
    /// How the write-free look got on (`read`, `too_large`,
    /// `changed_during_check`, `not_readable`, `copy_unreadable`); `None` when
    /// no look was taken or the file does not exist.
    pub check: Option<&'static str>,
}

impl DatabaseView {
    /// A database nobody looked at (the real selection in `process` mode, or a
    /// build without the embedded backend).
    fn not_inspected() -> Self {
        Self {
            path: None,
            exists: None,
            state: if EMBEDDED_COMPILED {
                "unchecked"
            } else {
                "not_compiled"
            },
            error: None,
            check: None,
        }
    }
}

#[cfg(feature = "embedded-memory")]
impl From<&crate::memory_store::OpenPlan> for DatabaseView {
    fn from(plan: &crate::memory_store::OpenPlan) -> Self {
        Self {
            path: Some(plan.path.display().to_string()),
            exists: plan.exists,
            state: plan.state,
            error: plan.state_error.clone(),
            check: plan.check.map(crate::memory_store::SchemaCheck::as_str),
        }
    }
}

/// The real selection: every command runs this, including the open of an
/// existing database (WAL setup, pending migrations, mode `0600`).
#[must_use]
pub fn select_detailed(mode: Mode, resolver: Resolver, database: Option<PathBuf>) -> Selection {
    select_inner(mode, resolver, database, Commit::Open)
}

/// The prediction behind `symdesk memory status`: [`select_detailed`] without
/// the final open. It runs the same routine and the same preconditions, so it
/// picks what the next command picks unless the database changes in between.
/// Creates, migrates and writes nothing.
#[must_use]
pub fn predict_detailed(mode: Mode, resolver: Resolver, database: Option<PathBuf>) -> Selection {
    select_inner(mode, resolver, database, Commit::Predict)
}

#[cfg(feature = "embedded-memory")]
fn inspect_for_prediction(database: Option<PathBuf>, commit: Commit) -> DatabaseView {
    if commit == Commit::Open {
        return DatabaseView::not_inspected();
    }
    let path = database.unwrap_or_else(crate::memory_store::default_database);
    DatabaseView::from(&crate::memory_store::plan_open(
        &path,
        crate::memory_store::Inspect::WriteFree,
    ))
}

#[cfg(not(feature = "embedded-memory"))]
fn inspect_for_prediction(_database: Option<PathBuf>, _commit: Commit) -> DatabaseView {
    DatabaseView::not_inspected()
}

/// Whether the selection performs the embedded open or only predicts it.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Commit {
    Open,
    Predict,
}

#[cfg(feature = "embedded-memory")]
impl Commit {
    /// The real selection looks like the open it is about to make; the
    /// prediction never writes (`memory_store::Inspect`).
    fn inspect(self) -> crate::memory_store::Inspect {
        match self {
            Self::Open => crate::memory_store::Inspect::ForOpen,
            Self::Predict => crate::memory_store::Inspect::WriteFree,
        }
    }
}

fn select_inner(
    mode: Mode,
    resolver: Resolver,
    database: Option<PathBuf>,
    commit: Commit,
) -> Selection {
    match mode {
        Mode::Process => Selection {
            selected: Ok(process_or_unavailable(resolver)),
            embedded_error: None,
            schema_action: SchemaAction::None,
            // The real `process` selection never touches the database; a
            // prediction still reports what is there.
            database: inspect_for_prediction(database, commit),
        },
        Mode::Embedded => embedded(database, commit),
        Mode::Auto => auto(resolver, database, commit),
    }
}

/// With the feature compiled in, `auto` is embedded when an existing database
/// passes the open's preconditions (and, for a real selection, opens), and
/// process otherwise. An existing database that is refused or cannot be opened,
/// or whose metadata cannot be read (a permission error is not an absent
/// file), falls back to process, with the reason kept for the unavailable
/// text. Failures after selection (a write that fails) are not retried through
/// the process backend; see `docs/one-core/k1-memory.md`, Known limits.
#[cfg(feature = "embedded-memory")]
fn auto(resolver: Resolver, database: Option<PathBuf>, commit: Commit) -> Selection {
    let path = database.unwrap_or_else(crate::memory_store::default_database);
    let plan = crate::memory_store::plan_open(&path, commit.inspect());
    // A metadata failure is an embedded-open failure, not an absent database:
    // it falls back with its reason, like a refused database.
    if plan.exists == Some(false) {
        return Selection {
            selected: Ok(process_or_unavailable(resolver)),
            embedded_error: None,
            schema_action: SchemaAction::None,
            database: DatabaseView::from(&plan),
        };
    }
    let schema_action = plan.action();
    let database = DatabaseView::from(&plan);
    match open_planned(path, &plan, commit) {
        Ok(selected) => Selection {
            selected: Ok(selected),
            embedded_error: None,
            schema_action,
            database,
        },
        Err(error) => Selection {
            selected: Ok(match process_or_unavailable(resolver) {
                Selected::Port(port) => Selected::Port(port),
                Selected::Unavailable(reason) => {
                    Selected::Unavailable(format!("{reason}; embedded memory unavailable: {error}"))
                }
            }),
            embedded_error: Some(error),
            schema_action: SchemaAction::Refuse,
            database,
        },
    }
}

/// Without the feature, `auto` is `process` exactly, including the frozen
/// unavailability text (the `--no-default-features` build).
#[cfg(not(feature = "embedded-memory"))]
fn auto(resolver: Resolver, _database: Option<PathBuf>, _commit: Commit) -> Selection {
    Selection {
        selected: Ok(process_or_unavailable(resolver)),
        embedded_error: None,
        schema_action: SchemaAction::None,
        database: DatabaseView::not_inspected(),
    }
}

fn process_or_unavailable(resolver: Resolver) -> Selected {
    if ToolCache::default()
        .has_tool(&resolver, "symmemory")
        .available
    {
        Selected::Port(Box::new(ProcessPort::new(resolver)))
    } else {
        Selected::Unavailable(PROCESS_UNAVAILABLE.to_owned())
    }
}

#[cfg(feature = "embedded-memory")]
fn embedded(database: Option<PathBuf>, commit: Commit) -> Selection {
    let path = database.unwrap_or_else(crate::memory_store::default_database);
    let plan = crate::memory_store::plan_open(&path, commit.inspect());
    let schema_action = plan.action();
    let database = DatabaseView::from(&plan);
    match open_planned(path, &plan, commit) {
        Ok(selected) => Selection {
            selected: Ok(selected),
            embedded_error: None,
            schema_action,
            database,
        },
        Err(error) => Selection {
            selected: Err(error.clone()),
            embedded_error: Some(error),
            schema_action: SchemaAction::Refuse,
            database,
        },
    }
}

/// Applies the preconditions of `plan` and, for a real selection, performs the
/// open (refusing a newer schema, migrating an older one). A missing file
/// stays missing.
#[cfg(feature = "embedded-memory")]
fn open_planned(
    path: PathBuf,
    plan: &crate::memory_store::OpenPlan,
    commit: Commit,
) -> Result<Selected, String> {
    if let Some(refusal) = &plan.refusal {
        return Err(refusal.clone());
    }
    if commit == Commit::Open {
        crate::memory_store::open_existing(&path)?;
    }
    Ok(Selected::Port(Box::new(
        crate::memory_store::EmbeddedPort::at(path),
    )))
}

#[cfg(not(feature = "embedded-memory"))]
fn embedded(_database: Option<PathBuf>, _commit: Commit) -> Selection {
    Selection {
        selected: Err(EMBEDDED_NOT_COMPILED.to_owned()),
        embedded_error: Some(EMBEDDED_NOT_COMPILED.to_owned()),
        schema_action: SchemaAction::None,
        database: DatabaseView::not_inspected(),
    }
}

/// Candidate matching over a listed set: exact (case-insensitive) names first,
/// then aliases, both in list order. This is `memory::resolve_candidates`
/// applied to rows the embedded store has already listed.
#[cfg(feature = "embedded-memory")]
pub(crate) fn match_candidates(
    entities: Vec<MemoryEntity>,
    label: &str,
) -> Option<Vec<CandidateMatch>> {
    let lower = label.to_lowercase();
    let (mut exact, mut aliases) = (Vec::new(), Vec::new());
    for entity in entities {
        if entity.name.to_lowercase() == lower {
            exact.push(CandidateMatch {
                entity,
                match_reason: "exact_name".to_owned(),
            });
            continue;
        }
        if entity
            .aliases
            .as_deref()
            .unwrap_or_default()
            .iter()
            .any(|alias| alias.to_lowercase() == lower)
        {
            aliases.push(CandidateMatch {
                entity,
                match_reason: "alias".to_owned(),
            });
        }
    }
    exact.extend(aliases);
    (!exact.is_empty()).then_some(exact)
}

/// What [`status_at`] reports: the backend the configured mode would select on
/// the next memory command, the database it would use, and why nothing is
/// available when nothing is. It is a prediction, taken without side effects.
///
/// Serialized (snake_case) as the `symdesk memory status --json` document.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct MemoryStatus {
    /// The configured selection: `process`, `embedded` or `auto`.
    pub mode: &'static str,
    /// The backend the next command would use: `embedded`, `process` or `none`.
    pub backend: &'static str,
    /// Whether a backend can serve memory calls. `false` is not an error: the
    /// commands that need memory answer "memory unavailable" and the rest work.
    pub available: bool,
    /// Whether this build carries the embedded backend (cargo feature
    /// `embedded-memory`, on by default).
    pub embedded_compiled: bool,
    /// The Brain memory database the embedded backend uses; `null` when this
    /// build has no embedded backend.
    pub database_path: Option<String>,
    /// Whether that file exists; `null` when it could not be inspected.
    pub database_exists: Option<bool>,
    /// `not_compiled`, `unchecked` (the file could not be inspected; see
    /// `schema_check` and [`status_at`]), `absent`,
    /// `current`, `older` (the first memory command migrates it forward),
    /// `newer` (written by a newer Brain; refused) or `unreadable`.
    pub schema_state: &'static str,
    /// How the look at the file got on, the reason behind `schema_state`:
    /// `read` (a private snapshot was taken and its schema read), `too_large`
    /// (database plus `-wal` above the size limit, nothing was copied),
    /// `changed_during_check` (the files kept changing, a writer is busy),
    /// `not_readable` (permissions or metadata of the original),
    /// `copy_unreadable` (the private copy could not be made or opened).
    /// `too_large`, `changed_during_check` and `copy_unreadable` mean the look
    /// could not be done without changing something, not that the database is
    /// broken: a real memory command may still open it. `null` when no file
    /// was looked at (absent, `process` mode's real selection, no embedded
    /// backend).
    pub schema_check: Option<&'static str>,
    /// What the next command does to the database schema: `none`,
    /// `migrate_on_first_use` (an older database is updated by the first
    /// command that opens it) or `refuse` (the open is refused and the file is
    /// left as it is).
    pub schema_action: &'static str,
    /// Why the embedded backend cannot use an existing or inspected database
    /// (refused newer schema, unreadable file, metadata failure, directory or
    /// file not writable), whether or not another backend took over.
    pub embedded_error: Option<String>,
    /// Whether a `symmemory` binary is on `PATH`.
    pub process_tool: bool,
    /// Why no backend is available; `null` when one is.
    pub reason: Option<String>,
}

/// Reports which backend `mode` would select on the next memory command, by
/// running the selection itself without its final open ([`predict_detailed`]).
/// It runs the same routine as [`select_detailed`] (`memory_store::plan_open`):
/// existence, Brain's own directory rule (Brain's `check_database_directory`,
/// the code its open runs) and the schema refusals are the same checks, so the
/// backend, `reason`, `embedded_error` and `schema_action` are what the next
/// command gets for those. On top, the status predicts from permissions alone
/// whether Brain's open would meet a missing write permission (a read-only
/// directory without existing writable `-wal`/`-shm` files, a read-only file
/// that needs a migration); the real selection does not predict, it opens and
/// reports that open's own error, so the *text* of such a failure differs
/// while the outcome is the same.
///
/// It performs no write of any kind and never opens the user's database with
/// SQLite: no database, directory, `-wal` or `-shm` file is created, changed,
/// removed, locked or `chmod`ed, whatever WAL files exist and whatever else
/// this process or another has open. The schema is read from a private
/// snapshot: the database and its `-wal` are copied with plain reads into a
/// `0700` directory under the process temp directory (`TMPDIR`; as much space
/// as the files take, at most `memory_store::SNAPSHOT_MAX_BYTES`), only that
/// copy is opened, and the directory is removed again (`memory_store::look`).
/// Where no consistent snapshot can be had (too large, a writer keeps changing
/// the files, the copy cannot be made) `schema_state` is `unchecked` with
/// `schema_check` naming the reason, and the prediction is conservative
/// (`refuse`), although the next command may open that database. The only other
/// work is the existing `symmemory version --json` probe when the process
/// backend is considered or `process_tool` is looked up.
///
/// Residual: this is a prediction. If the database changes between this call
/// and the next command (an update from Brain, a permission change), the
/// command may choose differently.
///
/// `database` of `None` resolves the location the `symbrain` CLI and gateway
/// use.
#[must_use]
pub fn status_at(mode: Mode, resolver: &Resolver, database: Option<PathBuf>) -> MemoryStatus {
    let selection = predict_detailed(mode, resolver.clone(), database);
    let (backend, reason) = match &selection.selected {
        Ok(Selected::Port(port)) => (port.backend(), None),
        Ok(Selected::Unavailable(reason)) => ("none", Some(reason.clone())),
        Err(error) => ("none", Some(error.clone())),
    };
    // The file may be unusable although selection did not try it (`process`
    // mode); selection's own failure wins when it has one.
    let embedded_error = if backend == "embedded" {
        None
    } else {
        selection.embedded_error.or(selection.database.error)
    };
    let process_tool = backend == "process"
        || ToolCache::default()
            .has_tool(resolver, "symmemory")
            .available;
    MemoryStatus {
        mode: mode.as_str(),
        backend,
        available: backend != "none",
        embedded_compiled: EMBEDDED_COMPILED,
        database_path: selection.database.path,
        database_exists: selection.database.exists,
        schema_state: selection.database.state,
        schema_check: selection.database.check,
        schema_action: selection.schema_action.as_str(),
        embedded_error,
        process_tool,
        reason,
    }
}
