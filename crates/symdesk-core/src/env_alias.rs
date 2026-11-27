//! Legacy-to-new environment aliases for the unified product.
//!
//! Test and oracle variables keep their names; only user-facing configuration
//! is renamed. New names win, old names are read as a fallback through
//! v0.17.x, and the frozen `symdesk` test binary never enters this path.

use std::collections::BTreeMap;
use std::ffi::OsString;

/// User-facing `SYMDESK_*` variables that gain a `SYMAIRA_*` spelling.
///
/// Derived from inventory 5a (`Dev/evidence/.../n3/rename-inventory.md`): only
/// configuration/secret names are aliased. Test/oracle seams keep their names,
/// so a newly added `SYMDESK_PORT_*` or fixture variable is never renamed by
/// accident. `SYMDESK_PRE_RUST_BACKUP` is kept as an already-shipped alias.
#[rustfmt::skip]
const USER_FACING: &[&str] = &[
    "SYMDESK_AGENT_MAX_ITERATIONS",
    "SYMDESK_ANTHROPIC_URL",
    "SYMDESK_COMPLETION_DESCRIPTIONS",
    "SYMDESK_DATASET_EXPORT_MAX_SENSITIVITY",
    "SYMDESK_HERMES_SESSION",
    "SYMDESK_HISTORY_CHECKPOINT_MAX_AGE_DAYS",
    "SYMDESK_HISTORY_MAX_AGE_DAYS",
    "SYMDESK_HISTORY_MAX_PER_FILE",
    "SYMDESK_INBOX",
    "SYMDESK_INDEX_STATUS_PHASE",
    "SYMDESK_LANG",
    "SYMDESK_LLM_API_KEY",
    "SYMDESK_LLM_MODEL",
    "SYMDESK_LLM_PROVIDER",
    "SYMDESK_MAX_TOKENS",
    "SYMDESK_MEMORY",
    "SYMDESK_OCR_LANGUAGE",
    "SYMDESK_OLLAMA_MODEL",
    "SYMDESK_OLLAMA_URL",
    "SYMDESK_PAPERLESS_TOKEN_REF",
    "SYMDESK_PRE_RUST_BACKUP",
    "SYMDESK_RECIPE_RUNNER",
    "SYMDESK_RESULTS_MAX_AGE_DAYS",
    "SYMDESK_RESULTS_MAX_PER_TASK",
    "SYMDESK_REVIEW_THRESHOLD",
    "SYMDESK_SERVER_LISTEN",
    "SYMDESK_SERVER_TOKEN",
    "SYMDESK_SERVER_URL",
    "SYMDESK_SERVE_MEMORY",
    "SYMDESK_SIDECAR",
    "SYMDESK_STORAGE_PATH_TEMPLATE",
    "SYMDESK_TLS_CERT",
    "SYMDESK_TLS_KEY",
    "SYMDESK_TRASH_RETENTION_DAYS",
    "SYMDESK_VAULT",
    "SYMDESK_WORKER_ENGINE",
    "SYMDESK_WORKER_ID",
    "SYMDESK_WORKER_TOKEN",
];

/// Variables whose names stay unchanged in both programs (test/oracle seams).
pub const KEEP_OLD: &[&str] = &[
    "SYMDESK_ADMIN_TOKEN",
    "SYMDESK_ARGS_FILE",
    "SYMDESK_CFG_CAPTURE_DIR",
    "SYMDESK_EMBEDDED_TEST_CHILD_DB",
    "SYMDESK_EMBEDDED_TEST_CHILD_TAG",
    "SYMDESK_HISTORY_ORACLE",
    "SYMDESK_INDEX_ENV_LOCK",
    "SYMDESK_PATHRULE_CASE",
    "SYMDESK_PG_ADMIN_DSN",
    "SYMDESK_PORT_INTERRUPT_PAYLOAD_FILE",
    "SYMDESK_PORT_INTERRUPT_READY",
    "SYMDESK_PORT_INTERRUPT_TARGET",
    "SYMDESK_PORT_INTERRUPT_WRITER",
    "SYMDESK_RESOLUTION_CHILD_OUT",
    "SYMDESK_RETENTION_MODE_CHILD",
    "SYMDESK_RETENTION_MODE_ROOT",
    "SYMDESK_RETENTION_STATE_SPECIAL_FILE_CASE",
    "SYMDESK_RETENTION_STATE_SPECIAL_FILE_READY",
    "SYMDESK_SERVE_IO_CHILD",
    "SYMDESK_SERVE_IO_VAULT",
    "SYMDESK_SIGNALS_ONLY",
    "SYMDESK_STATUS_CYCLER",
    "SYMDESK_STATUS_WRITER",
    "SYMDESK_UNUSED_BINARY",
    "SYMDESK_UPDATE_FIXTURES",
    "SYMDESK_VAULT_EXTRA",
    "SYMDESK_VERSION",
];

/// The new name of a legacy user-facing variable, if it has one.
#[must_use]
pub fn new_name(old: &str) -> Option<String> {
    if !USER_FACING.contains(&old) || KEEP_OLD.contains(&old) {
        return None;
    }
    let suffix = old.strip_prefix("SYMDESK_")?;
    if suffix.is_empty() {
        return None;
    }
    Some(format!("SYMAIRA_{suffix}"))
}

/// The legacy name of a new variable, if it has one.
#[must_use]
pub fn old_name(new: &str) -> Option<String> {
    let suffix = new.strip_prefix("SYMAIRA_")?;
    let old = format!("SYMDESK_{suffix}");
    new_name(&old)
        .as_ref()
        .is_some_and(|mapped| mapped == new)
        .then_some(old)
}

/// Adds both spellings to an environment snapshot, with the new name winning.
/// Used by the config loader so existing `SYMDESK_*` call sites see new values.
pub fn add_aliases(environment: &mut BTreeMap<String, String>) {
    let keys: Vec<String> = environment.keys().cloned().collect();
    for key in keys {
        let (old, new) = if let Some(new) = new_name(&key) {
            (key.clone(), new)
        } else if let Some(old) = old_name(&key) {
            (old, key.clone())
        } else {
            continue;
        };
        let value = environment
            .get(&new)
            .or_else(|| environment.get(&old))
            .cloned();
        if let Some(value) = value {
            environment.insert(old, value.clone());
            environment.insert(new, value);
        }
    }
}

/// Resolves one legacy name against the process environment.
#[must_use]
pub fn var_os(name: &str) -> Option<OsString> {
    value_from(
        name,
        |key| std::env::var_os(key),
        crate::namespace::unified(),
    )
}

/// String variant of [`var_os`], with the same alias precedence.
///
/// # Errors
/// Returns `NotUnicode` for an invalid value and `NotPresent` when unset.
pub fn var(name: &str) -> Result<String, std::env::VarError> {
    let value = value_from(
        name,
        |key| std::env::var_os(key),
        crate::namespace::unified(),
    );
    match value {
        Some(value) => value.into_string().map_err(std::env::VarError::NotUnicode),
        None => Err(std::env::VarError::NotPresent),
    }
}

/// Pure alias lookup, used by process entrypoints and unit tests.
pub fn value_from<F>(name: &str, lookup: F, unified: bool) -> Option<OsString>
where
    F: Fn(&str) -> Option<OsString>,
{
    if !unified {
        return lookup(name);
    }
    if let Some(new) = new_name(name) {
        lookup(&new).or_else(|| lookup(name))
    } else {
        lookup(name)
    }
}

/// True when this variable is a legacy user-facing name under the new program.
#[must_use]
pub fn needs_notice(name: &str) -> bool {
    crate::namespace::unified() && new_name(name).is_some()
}

#[cfg(test)]
mod tests {
    use super::{add_aliases, new_name, old_name, value_from};
    use std::collections::BTreeMap;
    use std::ffi::OsString;

    #[test]
    fn renames_only_user_facing_variables() {
        assert_eq!(new_name("SYMDESK_VAULT").as_deref(), Some("SYMAIRA_VAULT"));
        assert_eq!(
            new_name("SYMDESK_LLM_API_KEY").as_deref(),
            Some("SYMAIRA_LLM_API_KEY")
        );
        assert_eq!(new_name("SYMDESK_PORT_INTERRUPT_READY"), None);
        assert_eq!(new_name("SYMDESK_VERSION"), None);
        assert_eq!(old_name("SYMAIRA_VAULT").as_deref(), Some("SYMDESK_VAULT"));
        assert_eq!(old_name("SYMAIRA_PORT_INTERRUPT_READY"), None);
    }

    #[test]
    fn allow_list_covers_user_variables_and_rejects_test_seams() {
        for name in [
            "SYMDESK_MEMORY",
            "SYMDESK_SIDECAR",
            "SYMDESK_SERVER_TOKEN",
            "SYMDESK_VAULT",
        ] {
            assert!(new_name(name).is_some(), "{name} must be aliased");
        }
        for name in [
            "SYMDESK_PORT_INTERRUPT_READY",
            "SYMDESK_PORT_INTERRUPT_WRITER",
            "SYMDESK_VERSION",
            "SYMDESK_RETENTION_STATE_SPECIAL_FILE_READY",
            "SYMDESK_UNUSED_BINARY",
        ] {
            assert_eq!(new_name(name), None, "{name} is a test seam");
        }
    }

    #[test]
    fn new_name_wins_in_snapshots_and_lookups() {
        let mut snapshot = BTreeMap::from([
            ("SYMDESK_VAULT".to_owned(), "/old".to_owned()),
            ("SYMAIRA_VAULT".to_owned(), "/new".to_owned()),
        ]);
        add_aliases(&mut snapshot);
        assert_eq!(snapshot["SYMDESK_VAULT"], "/new");
        assert_eq!(snapshot["SYMAIRA_VAULT"], "/new");

        let env = |name: &str| match name {
            "SYMDESK_VAULT" => Some(OsString::from("/old")),
            "SYMAIRA_VAULT" => Some(OsString::from("/new")),
            _ => None,
        };
        assert_eq!(
            value_from("SYMDESK_VAULT", env, true),
            Some(OsString::from("/new"))
        );
        assert_eq!(
            value_from("SYMDESK_VAULT", env, false),
            Some(OsString::from("/old")),
            "frozen binaries never see the alias"
        );
    }
}
