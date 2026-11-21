//! Additive entity API for embedders (Desktop): look up, ensure and relate
//! entities **by name**, resolving the ids that are already stored.
//!
//! Entities enter the store under three id schemes: UUIDs from the CLI write
//! path (`cli_entity::link_bytes`), `memory-<sha256[..32]>` from the MCP
//! `relate` tool and arbitrary ids replicated by sync. [`Store::relate`]
//! derives the stable-hash id from the name and ignores the insert when the
//! name already exists under another id, so its relation row then points at an
//! id that is not in `entities` (foreign key failure). That behaviour is sealed
//! by the MCP oracles and is deliberately left alone; [`Store::relate_named`]
//! resolves the stored ids instead. It is strict: it never creates an entity
//! (use [`Store::ensure_entity`] first).
//!
//! # Mapping of the legacy `symmemory` calls
//!
//! The 30 recorded calls in `testdata/port/ai/compose-memory.json` (the Go-era
//! `symmemory` binary Desktop shelled out to) map as follows:
//!
//! | Desktop call | Legacy argv | This API |
//! |---|---|---|
//! | `ShowEntity(name)` | `entity show <name> --output json`, exit 1 + `entity not found` when absent | [`Store::entity_by_name`]; `Ok(None)` is the "not found" case |
//! | `EnsureEntity(name, type)` | `entity show`, then `entity add <name> --type <t>` when absent, then `entity show` again | [`Store::ensure_entity`]: one call, same result |
//! | `EnsureEntity` mode `race` (`add` fails with `unique constraint`, the following `show` succeeds) | | a lost insert race is not an error: the winner's row is returned with `created == false` |
//! | `RelateEntities(from, rel, to)` | `entity relate <from> <rel> <to>` | [`Store::relate_named`] (argument order `from, relation, to`, unlike [`Store::relate`]'s `from, to, relation`); a missing endpoint is [`RelateError::EndpointNotFound`] |
//!
//! Semantics fixed here because the archived binary is gone (unverified
//! against it; defined by the recorded calls and the store's own rules):
//!
//! * **Type default.** Desktop always passes a type. A blank type becomes
//!   `other`, the type of every implicitly created entity (`link_bytes`,
//!   `relate`). The type is not validated.
//! * **Duplicates.** Names are unique case-insensitively (`entities.name` is
//!   `UNIQUE COLLATE NOCASE`) and lookups also match aliases
//!   (`entities_aliases`), exactly like `Store::resolve_entity_id`. Ensuring an
//!   existing entity returns it unchanged: type and description are **not**
//!   updated and no audit row is written (the recorded `EnsureEntity` call on
//!   an existing `Ann` issues only `entity show`).
//! * **Whitespace.** Names are trimmed; a blank name is
//!   `StoreError::Invalid`, except in `entity_by_name`, where it cannot match
//!   and yields `Ok(None)` (recorded `ResolveCandidates` with `"   "`).
//! * **Missing relate endpoints** are an error, not an implicit creation (the
//!   recorded calls do not show whether the legacy binary created them; a
//!   typo must not silently create an `other` entity). Desktop ensures both
//!   endpoints first.
//! * **Concurrency.** Writes take the writer lock up front (IMMEDIATE), like
//!   `migration.rs`; a deferred read-then-write transaction would fail with
//!   `SQLITE_BUSY_SNAPSHOT` when another process commits in between.
//! * **New ids** are UUIDs (the CLI write path), never derived from the name.
//!
//! `set --value … --entities a,b` needs no new method: the entity names go in
//! `SetOptions::entities` and are linked best-effort by the existing path.

use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde_json::{Value, json};

use crate::model::{Store, StoreError};

const DEFAULT_TYPE: &str = "other";

/// Outcome of [`Store::ensure_entity`].
#[derive(Debug, Clone, PartialEq)]
pub struct EnsuredEntity {
    /// The stored row, shaped like [`Store::entities`] items.
    pub entity: Value,
    /// `true` when this call inserted the row.
    pub created: bool,
}

/// Which endpoint of [`Store::relate_named`] failed to resolve.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RelateEndpoint {
    /// The `from` argument.
    From,
    /// The `to` argument.
    To,
}

/// Failure of [`Store::relate_named`].
#[derive(Debug)]
pub enum RelateError {
    /// The endpoint names no stored entity (neither by name nor by alias).
    /// Nothing was written; call [`Store::ensure_entity`] first to create it.
    EndpointNotFound {
        /// Which argument did not resolve (`from` is checked first).
        endpoint: RelateEndpoint,
        /// The trimmed name the caller passed.
        name: String,
    },
    /// Validation or SQLite failure.
    Store(StoreError),
}

impl std::fmt::Display for RelateError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::EndpointNotFound { endpoint, name } => {
                let role = match endpoint {
                    RelateEndpoint::From => "from",
                    RelateEndpoint::To => "to",
                };
                write!(
                    formatter,
                    "entity {name:?} ('{role}' of the relation) does not exist; create it with ensure_entity first"
                )
            }
            Self::Store(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for RelateError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::EndpointNotFound { .. } => None,
            Self::Store(error) => Some(error),
        }
    }
}

impl From<StoreError> for RelateError {
    fn from(error: StoreError) -> Self {
        Self::Store(error)
    }
}

impl From<rusqlite::Error> for RelateError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Store(error.into())
    }
}

impl Store {
    /// Looks an entity up by name, then by alias (case-insensitive), the way
    /// `symmemory entity show <name>` did. A blank or unknown name is `None`.
    ///
    /// The row has the keys of [`Store::entities`] items.
    ///
    /// # Errors
    /// Returns a `StoreError` when SQLite access fails or an entity row is
    /// unreadable (the shipped scan diagnostics).
    pub fn entity_by_name(&self, name: &str) -> Result<Option<Value>, StoreError> {
        let name = name.trim();
        if name.is_empty() {
            return Ok(None);
        }
        let conn = self.lock()?;
        let Some(id) = crate::cli_entity::resolve(&conn, name.as_bytes())? else {
            return Ok(None);
        };
        Ok(entity_row(&conn, &id)?)
    }

    /// Returns the entity called `name` (or aliased so), creating it with
    /// `entity_type` when absent and writing the `entity_create` audit row
    /// exactly like the implicit creation of `cli_entity::link_bytes`.
    ///
    /// Idempotent: an existing entity is returned unchanged with
    /// `created == false`.
    ///
    /// # Errors
    /// `StoreError::Invalid` for a blank name; SQLite failures otherwise.
    pub fn ensure_entity(
        &self,
        name: &str,
        entity_type: &str,
        actor: &str,
    ) -> Result<EnsuredEntity, StoreError> {
        self.ensure_entity_with_audit(name, entity_type, actor, true)
    }

    /// [`Store::ensure_entity`] with the `retention.audit_log_enabled` gate:
    /// with `audit_enabled == false` the `entity_create` row is skipped, as
    /// the CLI write path does.
    ///
    /// # Errors
    /// `StoreError::Invalid` for a blank name; SQLite failures otherwise.
    pub fn ensure_entity_with_audit(
        &self,
        name: &str,
        entity_type: &str,
        actor: &str,
        audit_enabled: bool,
    ) -> Result<EnsuredEntity, StoreError> {
        let name = required(name, "entity_ensure", "name")?;
        let mut conn = self.lock()?;
        // Hot path: an existing entity is read in autocommit mode without
        // taking the writer lock.
        if let Some(id) = crate::cli_entity::resolve(&conn, name.as_bytes())?
            && let Some(entity) = entity_row(&conn, &id)?
        {
            return Ok(EnsuredEntity {
                entity,
                created: false,
            });
        }
        // A write is needed. The writer lock is taken up front: a deferred
        // transaction that reads and then writes fails immediately with
        // SQLITE_BUSY_SNAPSHOT (busy_timeout does not retry it) when another
        // process commits in between, exactly like `migration.rs`. Inside the
        // IMMEDIATE transaction the lookup is repeated, so a concurrent
        // creator's row is returned instead of an error.
        let transaction = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let (id, created) = ensure_in(&transaction, name, entity_type, actor, audit_enabled)?;
        let entity = entity_row(&transaction, &id)?
            .ok_or_else(|| StoreError::Invalid(format!("entity {name:?} vanished after insert")))?;
        transaction.commit()?;
        Ok(EnsuredEntity { entity, created })
    }

    /// Creates the relation `from --relation--> to` between **stored**
    /// entities, resolving each endpoint by name or alias to the id it already
    /// has (UUID, sync or stable-hash id).
    ///
    /// **Strict:** a missing endpoint is [`RelateError::EndpointNotFound`]
    /// (`from` is checked first) and nothing is written; a typo never creates
    /// an entity. Call [`Store::ensure_entity`] first for endpoints that may
    /// not exist (Desktop's recorded flow: show, add, relate). Because no
    /// entity is created here, no `entity_create` audit row is written and
    /// `retention.audit_log_enabled` has nothing to gate (review I-2).
    ///
    /// Idempotent per `(from, to, relation)`: a repeat only bumps
    /// `updated_at`. Unlike [`Store::relate`] the arguments are
    /// `from, relation, to` and ids are never derived from names. The write
    /// runs in an IMMEDIATE transaction, so a concurrent writer is waited for
    /// (up to the connection's busy timeout) instead of failing with
    /// `database is locked`.
    ///
    /// Returns `{"from","relation","to","from_id","to_id"}`; `from`/`to` are
    /// the **stored** entity names (an alias or other casing resolves to the
    /// canonical name), `relation` is the trimmed argument.
    ///
    /// # Errors
    /// [`RelateError::EndpointNotFound`] for an unknown endpoint;
    /// [`RelateError::Store`] with `StoreError::Invalid` when an argument is
    /// blank, or a SQLite failure (nothing is kept on failure).
    pub fn relate_named(
        &self,
        from: &str,
        relation: &str,
        to: &str,
        actor: &str,
    ) -> Result<Value, RelateError> {
        let from = required(from, "entity_relate", "from")?;
        let relation = required(relation, "entity_relate", "relation")?;
        let to = required(to, "entity_relate", "to")?;
        let mut conn = self.lock()?;
        // See `ensure_entity_with_audit`: resolve and write under one writer
        // lock so a concurrent commit cannot invalidate the read snapshot.
        let transaction = conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        let (from_id, from_name) = stored_endpoint(&transaction, from, RelateEndpoint::From)?;
        let (to_id, to_name) = stored_endpoint(&transaction, to, RelateEndpoint::To)?;
        let now = crate::gotime::format(chrono::Utc::now());
        let id = crate::entity::stable_id(&["relation", &from_id, &to_id, relation]);
        transaction.execute(
            "INSERT INTO entity_relations(from_entity_id,to_entity_id,relation_type,created_by,created_at,id,updated_at) VALUES(?,?,?,?,?,?,?) ON CONFLICT(from_entity_id,to_entity_id,relation_type) DO UPDATE SET updated_at=excluded.updated_at",
            params![from_id, to_id, relation, actor, now, id, now],
        )?;
        transaction.commit()?;
        Ok(symbrain_core::json_order::sorted(json!({
            "from": from_name, "relation": relation, "to": to_name,
            "from_id": from_id, "to_id": to_id,
        })))
    }
}

/// Resolves a relation endpoint to its stored `(id, name)`.
fn stored_endpoint(
    conn: &Connection,
    name: &str,
    endpoint: RelateEndpoint,
) -> Result<(String, String), RelateError> {
    let not_found = || RelateError::EndpointNotFound {
        endpoint,
        name: name.to_owned(),
    };
    let id = crate::cli_entity::resolve(conn, name.as_bytes())?.ok_or_else(not_found)?;
    let stored: Option<String> = conn
        .query_row("SELECT name FROM entities WHERE id=?", [&id], |row| {
            row.get(0)
        })
        .optional()?;
    Ok((id, stored.ok_or_else(not_found)?))
}

fn required<'a>(value: &'a str, tool: &str, field: &str) -> Result<&'a str, StoreError> {
    let value = value.trim();
    if value.is_empty() {
        return Err(StoreError::Invalid(format!(
            "invalid arguments for '{tool}': '{field}' is required"
        )));
    }
    Ok(value)
}

/// Resolves `name` (then alias) or inserts it; returns `(id, created)`.
fn ensure_in(
    conn: &Connection,
    name: &str,
    entity_type: &str,
    actor: &str,
    audit_enabled: bool,
) -> Result<(String, bool), StoreError> {
    if let Some(id) = crate::cli_entity::resolve(conn, name.as_bytes())? {
        return Ok((id, false));
    }
    let entity_type = match entity_type.trim() {
        "" => DEFAULT_TYPE,
        trimmed => trimmed,
    };
    let id = crate::write::new_uuid();
    let now = crate::gotime::format(chrono::Utc::now());
    // Only a uniqueness conflict is the benign "someone else created it"
    // case (recorded `EnsureEntity` mode `race`); NOT NULL/CHECK/FK failures
    // must surface. Callers hold the writer lock, so a conflict here means an
    // alias/name collision the lookup above could not see.
    match conn.execute(
        "INSERT INTO entities(id,name,type,aliases,description,created_by,created_at,updated_at) VALUES(?,?,?,'[]','',?,?,?)",
        params![id, name, entity_type, actor, now, now],
    ) {
        Ok(_) => {}
        Err(error) if is_unique_violation(&error) => {
            return match crate::cli_entity::resolve(conn, name.as_bytes())? {
                Some(winner) => Ok((winner, false)),
                None => Err(error.into()),
            };
        }
        Err(error) => return Err(error.into()),
    }
    if audit_enabled {
        let detail = format!(
            "{{\"name\":{},\"type\":{}}}",
            crate::gotext::json_string(name.as_bytes()),
            crate::gotext::json_string(entity_type.as_bytes()),
        );
        let _ = conn.execute(
            "INSERT INTO audit_log(id,action,target_type,target_id,actor,detail,created_at) VALUES(?,'entity_create','entity',?,CAST(? AS TEXT),?,?)",
            params![
                crate::write::new_uuid(),
                id,
                crate::set_pipeline::NullBytes(actor.as_bytes()),
                detail,
                crate::gotime::format(chrono::Utc::now()),
            ],
        );
    }
    Ok((id, true))
}

fn is_unique_violation(error: &rusqlite::Error) -> bool {
    matches!(
        error,
        rusqlite::Error::SqliteFailure(failure, _)
            if failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_UNIQUE
                || failure.extended_code == rusqlite::ffi::SQLITE_CONSTRAINT_PRIMARYKEY
    )
}

fn entity_row(conn: &Connection, id: &str) -> rusqlite::Result<Option<Value>> {
    conn.query_row(
        "SELECT id,name,type,aliases,description,created_by,created_at,updated_at FROM entities WHERE id=?",
        [id],
        |row| {
            Ok(symbrain_core::json_order::sorted(json!({
                "id": row.get::<_, String>(0)?, "name": row.get::<_, String>(1)?,
                "type": row.get::<_, String>(2)?,
                "aliases": serde_json::from_str::<Value>(&row.get::<_, String>(3)?).unwrap_or_else(|_| json!([])),
                "description": row.get::<_, String>(4)?, "created_by": row.get::<_, String>(5)?,
                "created_at": row.get::<_, String>(6)?, "updated_at": row.get::<_, String>(7)?
            })))
        },
    )
    .optional()
}
