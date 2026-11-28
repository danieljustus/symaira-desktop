//! Legacy-to-new environment aliases for Brain's agent namespace.
//!
//! User-facing `SYMBRAIN_*` variables are also readable as
//! `SYMAIRA_AGENTS_*`; the new spelling wins through v0.17.x. Test, oracle and
//! build-time variables are deliberately not renamed.

use std::ffi::OsString;

/// User-facing `SYMBRAIN_*` variables that gain a `SYMAIRA_AGENTS_*` spelling.
/// Fixture, oracle and build seams keep their names (inventory 5a and spec §6).
#[rustfmt::skip]
const USER_FACING: &[&str] = &[
    "SYMBRAIN_AUDIT_ENABLED",
    "SYMBRAIN_DEFAULT_PROFILE",
    "SYMBRAIN_DENY_PRIVILEGE_SKIPS",
    "SYMBRAIN_JWT",
    "SYMBRAIN_MEMORY_DB",
    "SYMBRAIN_MEMORY_DB_PATH",
    "SYMBRAIN_MEMORY_SYNC_RELAY_PASSPHRASE",
    "SYMBRAIN_MEMORY_SYNC_TOKEN",
    "SYMBRAIN_MODULES_BROWSE",
    "SYMBRAIN_MODULES_SCOPE",
    "SYMBRAIN_PATTERNS_PROMOTION_THRESHOLD",
    "SYMBRAIN_SERVERS_DESK_BINARY_PATH",
    "SYMBRAIN_SERVERS_OPERATE_BINARY_PATH",
    "SYMBRAIN_SERVERS_SCOPE_BINARY_PATH",
    "SYMBRAIN_SERVERS_VAULT_BINARY_PATH",
    "SYMBRAIN_SKILLS_BASE_DIR",
    "SYMBRAIN_SKILLS_LIBRARY_DIR",
    "SYMBRAIN_USAGE_CLAUDE_HISTORY",
    "SYMBRAIN_USAGE_CODEX_HISTORY",
    "SYMBRAIN_USAGE_DISCOVERY_HELPER",
    "SYMBRAIN_USAGE_GROK_HISTORY",
    "SYMBRAIN_USAGE_OPENCODE_HISTORY",
];

/// Fixture/build seams that keep their original names.
pub const KEEP_OLD: &[&str] = &[
    "SYMBRAIN_VERSION",
    "SYMBRAIN_RAW_RELATIVE_CHILD",
    "SYMBRAIN_TEST_UNUSED_VAULT_CONFIG",
    "SYMBRAIN_RELEASE_BASE_URL",
    "SYMBRAIN_GO_BINARY",
];

/// The new name of a legacy Brain variable, if it has one.
#[must_use]
pub fn new_name(old: &str) -> Option<String> {
    if !USER_FACING.contains(&old) || KEEP_OLD.contains(&old) {
        return None;
    }
    let suffix = old.strip_prefix("SYMBRAIN_")?;
    if suffix.is_empty() {
        return None;
    }
    Some(format!("SYMAIRA_AGENTS_{suffix}"))
}

/// The legacy name of a new Brain variable, if it has one.
#[must_use]
pub fn old_name(new: &str) -> Option<String> {
    let suffix = new.strip_prefix("SYMAIRA_AGENTS_")?;
    let old = format!("SYMBRAIN_{suffix}");
    new_name(&old)
        .as_ref()
        .is_some_and(|mapped| mapped == new)
        .then_some(old)
}

/// Resolves a legacy Brain name against the process environment.
#[must_use]
pub fn var_os(name: &str) -> Option<OsString> {
    value_from(
        name,
        |key| std::env::var_os(key),
        crate::namespace::unified_layout(),
    )
}

/// String variant of [`var_os`].
///
/// # Errors
/// Returns `NotUnicode` when neither spelling is valid UTF-8 and `NotPresent`
/// when neither is set.
pub fn var(name: &str) -> Result<String, std::env::VarError> {
    let value = value_from(
        name,
        |key| std::env::var_os(key),
        crate::namespace::unified_layout(),
    );
    match value {
        Some(value) => value.into_string().map_err(std::env::VarError::NotUnicode),
        None => Err(std::env::VarError::NotPresent),
    }
}

/// Pure alias lookup, usable with injected environments in tests.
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

/// True when this variable produces a deprecation notice under `symaira`.
#[must_use]
pub fn needs_notice(name: &str) -> bool {
    crate::namespace::unified_layout() && new_name(name).is_some()
}

#[cfg(test)]
mod tests {
    use super::{new_name, old_name, value_from};
    use std::ffi::OsString;

    #[test]
    fn maps_user_variables_and_preserves_test_seams() {
        assert_eq!(
            new_name("SYMBRAIN_DEFAULT_PROFILE").as_deref(),
            Some("SYMAIRA_AGENTS_DEFAULT_PROFILE")
        );
        assert_eq!(
            new_name("SYMBRAIN_MEMORY_DB_PATH").as_deref(),
            Some("SYMAIRA_AGENTS_MEMORY_DB_PATH")
        );
        assert_eq!(new_name("SYMBRAIN_VERSION"), None);
        assert_eq!(new_name("SYMBRAIN_RAW_RELATIVE_CHILD"), None);
        assert_eq!(
            old_name("SYMAIRA_AGENTS_AUDIT_ENABLED").as_deref(),
            Some("SYMBRAIN_AUDIT_ENABLED")
        );
    }

    #[test]
    fn secrets_and_binary_paths_are_aliased_but_fixtures_are_not() {
        for name in [
            "SYMBRAIN_MEMORY_SYNC_TOKEN",
            "SYMBRAIN_MEMORY_SYNC_RELAY_PASSPHRASE",
            "SYMBRAIN_SERVERS_VAULT_BINARY_PATH",
            "SYMBRAIN_MEMORY_DB",
        ] {
            assert!(new_name(name).is_some(), "{name} must be aliased");
        }
        for name in [
            "SYMBRAIN_GO_BINARY",
            "SYMBRAIN_VERSION",
            "SYMBRAIN_ACTIVITY_CLI_ORACLE_FIXTURE",
        ] {
            assert_eq!(new_name(name), None, "{name} is a fixture seam");
        }
        let env = |name: &str| match name {
            "SYMBRAIN_MEMORY_SYNC_TOKEN" => Some(OsString::from("old-secret")),
            "SYMAIRA_AGENTS_MEMORY_SYNC_TOKEN" => Some(OsString::from("new-secret")),
            _ => None,
        };
        assert_eq!(
            super::value_from("SYMBRAIN_MEMORY_SYNC_TOKEN", env, true),
            Some(OsString::from("new-secret"))
        );
    }

    #[test]
    fn new_name_wins_only_in_the_unified_program() {
        let env = |name: &str| match name {
            "SYMBRAIN_DEFAULT_PROFILE" => Some(OsString::from("old")),
            "SYMAIRA_AGENTS_DEFAULT_PROFILE" => Some(OsString::from("new")),
            _ => None,
        };
        assert_eq!(
            value_from("SYMBRAIN_DEFAULT_PROFILE", env, true),
            Some(OsString::from("new"))
        );
        assert_eq!(
            value_from("SYMBRAIN_DEFAULT_PROFILE", env, false),
            Some(OsString::from("old"))
        );
    }
}
