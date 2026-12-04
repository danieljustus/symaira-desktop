//! Policy evaluation for the `desk` core alias (Symaira Desktop's `symdesk mcp`).
//!
//! `desk` is opt-in twice: enabling it grants no tool, and each exposed tool must
//! be named in `tools_allow` (exposed, gateway-side names). Write-class tools are
//! a separate concern: `desk_requires_write` decides whether the worker may start
//! with `--allow-write`.

use std::collections::BTreeSet;

use symbrain_policy::profile::parse::parse;
use symbrain_policy::{
    CORE_SERVER_ALIASES, DESK_DEFAULT_CALL_TIMEOUT_SECS, DESK_MIGRATION_WARNING_PREFIX, DESK_TOOLS,
    DESK_TOOLS_READ, Report, SERVER_DESK, ServerConfig, Verdict, desk_exposed_name,
    desk_requires_write, evaluate, is_core_alias, known_tools,
};

/// Live child catalog as `symdesk mcp --allow-write` lists it (child names).
fn live_child_tools() -> Vec<String> {
    let mut names: Vec<String> = DESK_TOOLS_READ
        .iter()
        .map(|name| {
            if *name == "desk_vault_health" {
                "vault_health".to_string()
            } else {
                (*name).to_string()
            }
        })
        .collect();
    for name in DESK_TOOLS
        .iter()
        .filter(|name| !DESK_TOOLS_READ.contains(name))
    {
        names.push(if *name == "desk_vault_health" {
            "vault_health".to_string()
        } else {
            (*name).to_string()
        });
    }
    names
}

fn desk_cfg(allow: &[&str], deny: &[&str]) -> ServerConfig {
    ServerConfig {
        enabled: true,
        tools_allow: allow.iter().map(|s| (*s).to_string()).collect(),
        tools_deny: deny.iter().map(|s| (*s).to_string()).collect(),
        ..ServerConfig::default()
    }
}

fn exposed_set(report: &Report) -> BTreeSet<String> {
    report.exposed.iter().cloned().collect()
}

#[test]
fn desk_is_a_core_alias_appended_after_the_existing_six() {
    assert_eq!(CORE_SERVER_ALIASES.len(), 7);
    assert_eq!(CORE_SERVER_ALIASES[6], SERVER_DESK);
    assert_eq!(
        &CORE_SERVER_ALIASES[..6],
        ["vault", "memory", "skills", "usage", "operate", "scope"]
    );
    assert!(is_core_alias("desk"));
}

#[test]
fn enabling_desk_without_allowlist_grants_no_tool() {
    let cfg = desk_cfg(&[], &[]);
    let live = live_child_tools();
    let report = evaluate(SERVER_DESK, &cfg, &live).expect("desk evaluates");
    assert!(
        report.exposed.is_empty(),
        "default-deny: {:?}",
        report.exposed
    );
    assert_eq!(
        report.exposed.len() + report.hidden.len() + report.unknown.len(),
        live.len()
    );
}

#[test]
fn disabled_desk_exposes_nothing() {
    let cfg = ServerConfig {
        enabled: false,
        tools_allow: vec!["desk_status".to_string()],
        ..ServerConfig::default()
    };
    let report = evaluate(SERVER_DESK, &cfg, &live_child_tools()).expect("desk evaluates");
    assert_eq!(report.exposed, [] as [std::string::String; 0]);
    assert!(!report.enabled);
}

#[test]
fn paperless_import_requires_explicit_write_exposure() {
    let tool = "import_paperless";
    let live = [tool.to_string()];
    for (cfg, exposed) in [
        (desk_cfg(&[], &[]), false),
        (desk_cfg(&[tool], &[]), true),
        (desk_cfg(&[tool], &[tool]), false),
    ] {
        let report = evaluate(SERVER_DESK, &cfg, &live).expect("desk evaluates");
        assert_eq!(desk_requires_write(&cfg), exposed, "worker write mode");
        assert_eq!(report.exposed.contains(&live[0]), exposed, "tool exposure");
    }
}

#[test]
fn allowlist_exposes_only_named_tools_by_exposed_name() {
    let cfg = desk_cfg(&["desk_status", "desk_search", "desk_docs"], &[]);
    let report = evaluate(SERVER_DESK, &cfg, &live_child_tools()).expect("desk evaluates");
    assert_eq!(
        exposed_set(&report),
        ["desk_docs", "desk_search", "desk_status"]
            .iter()
            .map(|s| (*s).to_string())
            .collect()
    );
    assert_eq!(report.verdict("desk_status"), Verdict::Exposed);
    assert_eq!(report.verdict("desk_ls"), Verdict::Hidden);
}

#[test]
fn vault_health_is_allowlisted_under_its_exposed_name_only() {
    let by_exposed = desk_cfg(&["desk_vault_health"], &[]);
    let report = evaluate(SERVER_DESK, &by_exposed, &live_child_tools()).expect("evaluates");
    assert_eq!(report.exposed, vec!["vault_health".to_string()]);

    // The bare child name is not a desk-alias name: it must not expose anything.
    let by_child = desk_cfg(&["vault_health"], &[]);
    let report = evaluate(SERVER_DESK, &by_child, &live_child_tools()).expect("evaluates");
    assert!(
        report.exposed.is_empty(),
        "bare vault_health must not be exposed via desk"
    );
}

#[test]
fn tools_deny_removes_an_allowlisted_tool_by_exposed_name() {
    let cfg = desk_cfg(&["desk_status", "desk_search"], &["desk_search"]);
    let report = evaluate(SERVER_DESK, &cfg, &live_child_tools()).expect("evaluates");
    assert_eq!(report.exposed, vec!["desk_status".to_string()]);
}

#[test]
fn names_outside_the_universe_are_default_denied_and_reported_unknown() {
    let cfg = desk_cfg(&["desk_status", "unknown_allowed_tool"], &[]);
    let mut live = live_child_tools();
    live.push("unknown_allowed_tool".to_string());
    live.push("mystery_tool".to_string());
    let report = evaluate(SERVER_DESK, &cfg, &live).expect("evaluates");
    assert_eq!(report.exposed, vec!["desk_status".to_string()]);
    assert_eq!(report.verdict("unknown_allowed_tool"), Verdict::Unknown);
    assert_eq!(report.verdict("mystery_tool"), Verdict::Unknown);
    assert!(report.unknown.contains(&"mystery_tool".to_string()));
}

#[test]
fn every_live_tool_lands_in_exactly_one_bucket() {
    let cfg = desk_cfg(
        &["desk_status", "room_status", "desk_vault_health"],
        &["room_status"],
    );
    let live = live_child_tools();
    let report = evaluate(SERVER_DESK, &cfg, &live).expect("evaluates");
    let mut seen = BTreeSet::new();
    for name in report
        .exposed
        .iter()
        .chain(&report.hidden)
        .chain(&report.unknown)
    {
        assert!(seen.insert(name.clone()), "duplicate bucket entry {name}");
    }
    assert_eq!(seen.len(), live.len());
}

#[test]
fn write_class_classification_comes_from_the_universe() {
    assert_eq!(DESK_TOOLS.len(), 66, "33 read + 33 write");
    assert_eq!(DESK_TOOLS_READ.len(), 33);
    for name in [
        "desk_status",
        "desk_related",
        "desk_vault_health",
        "room_status",
    ] {
        assert!(DESK_TOOLS_READ.contains(&name), "{name} must be read class");
    }
    for name in [
        "desk_ingest",
        "desk_note_new",
        "room_note_post",
        "add_rule",
        "split_pdf",
    ] {
        assert!(
            !DESK_TOOLS_READ.contains(&name),
            "{name} must be write class"
        );
        assert!(DESK_TOOLS.contains(&name), "{name} must be in the universe");
    }
}

#[test]
fn read_only_allowlist_never_requires_allow_write() {
    let cfg = desk_cfg(
        &[
            "desk_status",
            "desk_search",
            "desk_vault_health",
            "room_status",
        ],
        &[],
    );
    assert!(!desk_requires_write(&cfg));
    assert!(!desk_requires_write(&desk_cfg(&[], &[])));
}

#[test]
fn write_allowlist_requires_allow_write() {
    assert!(desk_requires_write(&desk_cfg(
        &["desk_status", "desk_ingest"],
        &[]
    )));
    assert!(desk_requires_write(&desk_cfg(&["room_note_post"], &[])));
}

#[test]
fn a_write_tool_removed_by_deny_does_not_require_allow_write() {
    assert!(!desk_requires_write(&desk_cfg(
        &["desk_ingest"],
        &["desk_ingest"]
    )));
}

#[test]
fn write_tool_names_outside_the_universe_do_not_count() {
    assert!(!desk_requires_write(&desk_cfg(
        &["unknown_allowed_tool"],
        &[]
    )));
}

#[test]
fn exposed_name_maps_only_the_vault_health_collision() {
    assert_eq!(desk_exposed_name("vault_health"), "desk_vault_health");
    assert_eq!(desk_exposed_name("desk_status"), "desk_status");
    assert_eq!(desk_exposed_name("vault_timeline"), "vault_timeline");
}

#[test]
fn known_tools_reports_the_desk_universe_as_exposed_names() {
    let names = known_tools(SERVER_DESK);
    assert_eq!(names.len(), 66);
    assert!(names.iter().any(|n| n == "desk_vault_health"));
    assert!(!names.iter().any(|n| n == "vault_health"));
}

#[test]
fn migration_warning_prefix_is_stable() {
    assert!(DESK_MIGRATION_WARNING_PREFIX.starts_with("servers.desk:"));
}

#[test]
fn default_desk_call_timeout_fits_document_tools() {
    assert_eq!(DESK_DEFAULT_CALL_TIMEOUT_SECS, 120);
}

#[test]
fn profile_accepts_desk_vault_and_call_timeout() {
    let profile = parse(
        "desk-profile",
        r#"
[profile]
name = "desk-profile"

[servers.desk]
enabled = true
vault = "/Users/daniel/Vault"
call_timeout = 200
tools_allow = ["desk_status"]
"#,
    )
    .expect("profile parses");
    let desk = profile.server("desk");
    assert!(desk.enabled);
    let options = profile.server_options("desk");
    assert_eq!(options.vault, "/Users/daniel/Vault");
    assert_eq!(options.call_timeout, Some(200));
    assert_eq!(desk.tools_allow, vec!["desk_status".to_string()]);
    assert!(
        profile.warnings.is_empty(),
        "unexpected warnings: {:?}",
        profile.warnings
    );
}

#[test]
fn declared_desk_without_timeout_keeps_the_default_unset() {
    let profile = parse(
        "desk-default",
        "[profile]\nname = \"desk-default\"\n\n[servers.desk]\nenabled = true\n",
    )
    .expect("profile parses");
    assert_eq!(profile.server_options("desk").call_timeout, None);
    assert_eq!(profile.server_options("desk").vault, "");
    assert!(
        profile.server_options.is_empty(),
        "no options serialize by default"
    );
}

#[test]
fn absent_desk_is_not_serialized_into_the_default_profile() {
    let profile = parse("plain", "[profile]\nname = \"plain\"\n").expect("parses");
    assert!(!profile.servers.contains_key("desk"));
}

#[test]
fn call_timeout_must_be_a_positive_integer_in_range() {
    for bad in ["0", "-5", "\"120\"", "3601"] {
        let text = format!(
            "[profile]\nname = \"bad\"\n\n[servers.desk]\nenabled = true\ncall_timeout = {bad}\n"
        );
        assert!(
            parse("bad", &text).is_err(),
            "call_timeout = {bad} must be rejected"
        );
    }
}

#[test]
fn foreign_desk_transport_is_ignored_with_a_migration_warning() {
    let profile = parse(
        "legacy",
        r#"
[profile]
name = "legacy"

[servers.desk]
enabled = true
command = "symdesk"
args = ["mcp"]
access = "read"
tools_allow = ["desk_status"]
"#,
    )
    .expect("legacy desk profile still loads");
    let desk = profile.server("desk");
    assert!(
        desk.command.is_empty(),
        "foreign transport must not survive"
    );
    assert_eq!(desk.args, [] as [std::string::String; 0]);
    assert_eq!(desk.tools_allow, vec!["desk_status".to_string()]);
    assert!(
        profile
            .warnings
            .iter()
            .any(|w| w.starts_with(DESK_MIGRATION_WARNING_PREFIX)),
        "migration warning missing: {:?}",
        profile.warnings
    );
}

#[test]
fn desk_timeouts_and_vault_are_not_applied_to_other_aliases() {
    let profile = parse(
        "scoped",
        r#"
[profile]
name = "scoped"

[servers.operate]
enabled = true
vault = "/nope"
"#,
    )
    .expect("parses");
    assert_eq!(profile.server_options("operate").vault, "");
    assert!(
        profile
            .warnings
            .iter()
            .any(|w| w.contains("servers.operate") && w.contains("vault")),
        "vault on a non-desk alias must warn: {:?}",
        profile.warnings
    );
}

#[test]
fn allowlist_entries_outside_the_universe_warn_once_per_name() {
    let profile = parse(
        "unknown",
        r#"
[profile]
name = "unknown"

[servers.desk]
enabled = true
tools_allow = ["desk_status", "vault_health", "vault_health", "mystery_tool"]
"#,
    )
    .expect("parses");
    let warnings: Vec<&String> = profile
        .warnings
        .iter()
        .filter(|w| w.starts_with("servers.desk: tools_allow entry"))
        .collect();
    // One warning per distinct name: the duplicate `vault_health` warns once.
    assert_eq!(warnings.len(), 2, "{:?}", profile.warnings);
    for name in ["\"vault_health\"", "\"mystery_tool\""] {
        let count = warnings.iter().filter(|w| w.contains(name)).count();
        assert_eq!(count, 1, "{name} warned {count} times: {warnings:?}");
    }
    assert!(
        profile
            .server("desk")
            .tools_allow
            .iter()
            .any(|name| name == "mystery_tool"),
        "the entries stay in the profile; only the exposure ignores them"
    );
}

#[test]
fn known_allowlist_entries_add_no_unknown_warning() {
    let profile = parse(
        "known",
        r#"
[profile]
name = "known"

[servers.desk]
enabled = true
tools_allow = ["desk_status", "desk_vault_health", "desk_related"]
"#,
    )
    .expect("parses");
    assert!(
        profile
            .warnings
            .iter()
            .all(|w| !w.starts_with("servers.desk: tools_allow entry")),
        "{:?}",
        profile.warnings
    );
}
