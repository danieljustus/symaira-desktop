//! The `desk` alias renames Desktop's `vault_health` to `desk_vault_health` in the
//! unified catalog, so it no longer collides with the credential vault's
//! `vault_health` (`health` namespaced by the `vault` alias).

use std::collections::BTreeMap;

use symbrain_catalog::{Catalog, ServerTools, Tool};
use symbrain_policy::{Report, Verdict};

fn exposed_report(server: &str, exposed: &[&str]) -> Report {
    Report {
        server: server.to_string(),
        enabled: true,
        mode: String::new(),
        exposed: exposed.iter().map(|name| (*name).to_string()).collect(),
        hidden: Vec::new(),
        unknown: Vec::new(),
        exposures: None,
    }
}

#[test]
fn vault_and_desk_health_coexist_without_collision() {
    let servers = vec![
        ServerTools {
            server: "vault".to_string(),
            tools: vec![Tool::new("health")],
            report: exposed_report("vault", &["health"]),
        },
        ServerTools {
            server: "desk".to_string(),
            tools: vec![Tool::new("vault_health"), Tool::new("desk_status")],
            report: exposed_report("desk", &["vault_health", "desk_status"]),
        },
    ];
    let catalog = Catalog::build(&servers).expect("no collision once desk renames its tool");

    assert_eq!(
        catalog.names(),
        ["desk_status", "desk_vault_health", "vault_health"]
    );
    let renamed = catalog
        .lookup("desk_vault_health")
        .expect("desk_vault_health present");
    assert_eq!(renamed.server, "desk");
    assert_eq!(
        renamed.original_name, "vault_health",
        "calls keep the Desktop name"
    );
    assert_eq!(renamed.verdict, Verdict::Exposed);
    let credential = catalog
        .lookup("vault_health")
        .expect("credential health present");
    assert_eq!(credential.server, "vault");
    assert_eq!(credential.original_name, "health");
}

#[test]
fn a_desk_tool_named_vault_health_is_renamed_even_when_hidden() {
    let servers = vec![ServerTools {
        server: "desk".to_string(),
        tools: vec![Tool::new("vault_health")],
        report: Report {
            server: "desk".to_string(),
            enabled: true,
            mode: String::new(),
            exposed: Vec::new(),
            hidden: vec!["vault_health".to_string()],
            unknown: Vec::new(),
            exposures: None,
        },
    }];
    let catalog = Catalog::build(&servers).expect("builds");
    assert!(catalog.lookup("vault_health").is_none());
    let entry = catalog
        .lookup("desk_vault_health")
        .expect("renamed entry exists");
    assert_eq!(entry.verdict, Verdict::Hidden);
    assert!(catalog.names().is_empty(), "hidden entries are not exposed");
}

#[test]
fn other_desk_names_are_unchanged() {
    let servers = vec![ServerTools {
        server: "desk".to_string(),
        tools: vec![Tool::new("desk_search"), Tool::new("vault_timeline")],
        report: exposed_report("desk", &["desk_search", "vault_timeline"]),
    }];
    let catalog = Catalog::build(&servers).expect("builds");
    assert_eq!(catalog.names(), ["desk_search", "vault_timeline"]);
}

#[test]
fn a_real_collision_between_two_desk_tools_still_fails() {
    let servers = vec![ServerTools {
        server: "desk".to_string(),
        tools: vec![Tool::new("vault_health"), Tool::new("desk_vault_health")],
        report: exposed_report("desk", &["vault_health", "desk_vault_health"]),
    }];
    let error = Catalog::build(&servers).expect_err("two desk tools map to one name");
    assert_eq!(error.name, "desk_vault_health");
    assert_eq!(error.existing, "desk");
    assert_eq!(error.server, "desk");
}

#[test]
fn rename_is_stable_across_input_order() {
    let mut orders: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for reversed in [false, true] {
        let mut servers = vec![
            ServerTools {
                server: "vault".to_string(),
                tools: vec![Tool::new("health")],
                report: exposed_report("vault", &["health"]),
            },
            ServerTools {
                server: "desk".to_string(),
                tools: vec![Tool::new("vault_health")],
                report: exposed_report("desk", &["vault_health"]),
            },
        ];
        if reversed {
            servers.reverse();
        }
        let catalog = Catalog::build(&servers).expect("builds");
        orders.insert(
            format!("{reversed}"),
            catalog
                .names()
                .iter()
                .map(|name| (*name).to_string())
                .collect(),
        );
    }
    assert_eq!(orders["false"], orders["true"]);
}

/// Pins the current mapping of `vault_timeline`, a desk name that lies in the
/// `vault_` namespace. Only the `vault` alias takes the `vault_` prefix; desk
/// names are never prefixed, so a future prefix rule that applies more widely
/// cannot silently rename or swallow a desk tool.
#[test]
fn desk_vault_timeline_keeps_its_name_and_owner() {
    let servers = vec![ServerTools {
        server: "desk".to_string(),
        tools: vec![Tool::new("vault_timeline")],
        report: exposed_report("desk", &["vault_timeline"]),
    }];
    let catalog = Catalog::build(&servers).expect("builds");
    let entry = catalog.lookup("vault_timeline").expect("desk name kept");
    assert_eq!(entry.server, "desk");
    assert_eq!(entry.original_name, "vault_timeline");
    assert_eq!(catalog.names(), ["vault_timeline"]);
}

/// The latent overlap, pinned as a hard error: a vault child `timeline` would be
/// prefixed to `vault_timeline` and collide with desk's `vault_timeline`. No such
/// vault tool exists today, so this only fires if the credential vault grows one.
#[test]
fn a_vault_child_named_timeline_collides_with_desk_vault_timeline() {
    let servers = vec![
        ServerTools {
            server: "desk".to_string(),
            tools: vec![Tool::new("vault_timeline")],
            report: exposed_report("desk", &["vault_timeline"]),
        },
        ServerTools {
            server: "vault".to_string(),
            tools: vec![Tool::new("timeline")],
            report: exposed_report("vault", &["timeline"]),
        },
    ];
    let error = Catalog::build(&servers).expect_err("the prefixed vault name collides");
    assert_eq!(error.name, "vault_timeline");
    let mut owners = [error.existing.as_str(), error.server.as_str()];
    owners.sort_unstable();
    assert_eq!(owners, ["desk", "vault"]);
}
