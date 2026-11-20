//! The memory port (K1, plan P3): one trait over the two memory backends.
//!
//! * [`ProcessPort`] wraps the frozen `memory.rs` adapter, which shells out to
//!   the retired `symmemory` binary. Its argv, error wording and deadlines are
//!   pinned by `testdata/port/ai/compose-memory.json` and stay byte-identical.
//! * `EmbeddedPort` (cargo feature `embedded-memory`, `memory_store.rs`) calls
//!   Brain's `symbrain-memory` in-process on the database file that the
//!   `symbrain` CLI and gateway share.
//!
//! Selection is `SYMDESK_MEMORY=process|embedded|auto`. The default is
//! `process`, so an unset variable behaves exactly as before this module.

use std::path::PathBuf;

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
    /// Shell out to `symmemory` (the default).
    Process,
    /// Use the linked Brain memory library; fail when it cannot be used.
    Embedded,
    /// Embedded when an existing database opens, otherwise process (never
    /// creates a database; see [`select_at`]).
    Auto,
}

/// Parses a `SYMDESK_MEMORY` value; an unset or empty value is `process`.
///
/// # Errors
///
/// Any value other than `process`, `embedded` or `auto` after trimming.
pub fn parse_mode(value: Option<&str>) -> Result<Mode, String> {
    match value.map(str::trim) {
        None | Some("" | "process") => Ok(Mode::Process),
        Some("embedded") => Ok(Mode::Embedded),
        Some("auto") => Ok(Mode::Auto),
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
    match std::env::var(ENV) {
        Ok(value) => parse_mode(Some(&value)),
        Err(std::env::VarError::NotPresent) => Ok(Mode::Process),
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
/// Selecting the embedded backend validates an existing database (the schema
/// check, and the migrating open) but never creates one: reads of a missing
/// database are empty, and the first write creates it.
///
/// `auto` uses the embedded store only when the database file already exists
/// (checked without coercing metadata errors to "absent"; such an error is an
/// embedded failure and falls back with its reason). It never creates a database; without one it is the process backend, or
/// unavailable when no `symmemory` is installed.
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
    match mode {
        Mode::Process => Ok(process_or_unavailable(resolver)),
        Mode::Embedded => embedded(database),
        Mode::Auto => auto(resolver, database),
    }
}

/// With the feature compiled in, `auto` is embedded when an existing database
/// opens, and process otherwise. An existing database that is refused or cannot
/// be opened, or whose metadata cannot be read (a permission error is not an
/// absent file), falls back to process, with the reason kept for the
/// unavailable text. Failures after selection (a write that fails) are not retried through
/// the process backend; see `docs/one-core/k1-memory.md`, Known limits.
#[cfg(feature = "embedded-memory")]
fn auto(resolver: Resolver, database: Option<PathBuf>) -> Result<Selected, String> {
    let path = database.unwrap_or_else(crate::memory_store::default_database);
    // A metadata failure is an embedded-open failure, not an absent database:
    // it falls back with its reason, like a refused database.
    let opened = match crate::memory_store::exists(&path) {
        Ok(false) => return Ok(process_or_unavailable(resolver)),
        Ok(true) => embedded_at(path),
        Err(error) => Err(error),
    };
    match opened {
        Ok(selected) => Ok(selected),
        Err(error) => match process_or_unavailable(resolver) {
            Selected::Port(port) => Ok(Selected::Port(port)),
            Selected::Unavailable(reason) => Ok(Selected::Unavailable(format!(
                "{reason}; embedded memory unavailable: {error}"
            ))),
        },
    }
}

/// Without the feature, `auto` is `process` exactly, including the frozen
/// unavailability text: the default build must not change for `auto` users.
#[cfg(not(feature = "embedded-memory"))]
fn auto(resolver: Resolver, _database: Option<PathBuf>) -> Result<Selected, String> {
    Ok(process_or_unavailable(resolver))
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
fn embedded(database: Option<PathBuf>) -> Result<Selected, String> {
    embedded_at(database.unwrap_or_else(crate::memory_store::default_database))
}

/// Validates an existing database at `path` (refusing a newer schema, migrating
/// an older one) and returns the port. A missing file stays missing.
#[cfg(feature = "embedded-memory")]
fn embedded_at(path: PathBuf) -> Result<Selected, String> {
    crate::memory_store::open_existing(&path)?;
    Ok(Selected::Port(Box::new(
        crate::memory_store::EmbeddedPort::at(path),
    )))
}

#[cfg(not(feature = "embedded-memory"))]
fn embedded(_database: Option<PathBuf>) -> Result<Selected, String> {
    Err(EMBEDDED_NOT_COMPILED.to_owned())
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
