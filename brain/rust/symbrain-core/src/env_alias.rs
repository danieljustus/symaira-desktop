//! Legacy-to-new environment aliases for Brain's agent namespace.
//!
//! User-facing `SYMBRAIN_*` variables are also readable as
//! `SYMAIRA_AGENTS_*`; the new spelling wins through v0.17.x. Test, oracle and
//! build-time variables are deliberately not renamed.

use std::ffi::OsString;

/// Fixture/build seams that keep their original names.
const KEEP_OLD: &[&str] = &[
    "SYMBRAIN_VERSION",
    "SYMBRAIN_RAW_RELATIVE_CHILD",
    "SYMBRAIN_TEST_UNUSED_VAULT_CONFIG",
    "SYMBRAIN_RELEASE_BASE_URL",
];

/// The new name of a legacy Brain variable, if it has one.
#[must_use]
pub fn new_name(old: &str) -> Option<String> {
    let suffix = old.strip_prefix("SYMBRAIN_")?;
    if suffix.is_empty() || KEEP_OLD.contains(&old) {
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
