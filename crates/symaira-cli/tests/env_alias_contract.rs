//! Alias and configuration-environment contract.
//!
//! These live in the `symaira` CLI test crate rather than in `symdesk-core`'s
//! unit tests: the frozen port-contract records the exact `symdesk-core` test
//! count, and the migration must not change it.

use std::{collections::BTreeMap, ffi::OsString};

use symdesk_core::{
    config::is_configuration_environment_name,
    env_alias::{add_aliases, new_name, old_name, value_from},
};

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

#[test]
fn new_names_come_from_the_allow_list_without_changing_the_frozen_legacy_set() {
    for name in [
        "SYMAIRA_SERVER_TOKEN",
        "SYMAIRA_WORKER_TOKEN",
        "SYMAIRA_ANTHROPIC_URL",
    ] {
        assert!(is_configuration_environment_name(name), "{name}");
    }
    // The frozen `symdesk` binary ignored non-UTF-8 values of these legacy
    // names; adding them would change its exit code.
    assert!(!is_configuration_environment_name("SYMDESK_SERVER_TOKEN"));
    assert!(!is_configuration_environment_name("SYMDESK_WORKER_TOKEN"));
    assert!(is_configuration_environment_name("SYMDESK_VAULT"));
}
