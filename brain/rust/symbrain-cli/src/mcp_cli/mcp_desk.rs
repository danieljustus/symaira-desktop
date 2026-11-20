//! The core `desk` alias in `symbrain mcp`: the bundled `symdesk mcp` worker's
//! argv, its per-call timeout, and the warnings for a legacy foreign `desk`.

use std::time::Duration;

use symbrain_policy::{
    DESK_DEFAULT_CALL_TIMEOUT_SECS, DESK_MIGRATION_WARNING_PREFIX, Profile, SERVER_DESK,
    ServerConfig, ServerOptions, desk_requires_write,
};

/// Per-call timeout of every backend without its own default (the broker default).
pub(crate) const DEFAULT_CALL_TIMEOUT_SECS: u64 = 30;

/// argv of the desk worker after its binary. `--vault` is a global flag, so it
/// precedes the subcommand; `--allow-write` is passed only for a write-class
/// allowlist, so a read-only profile never gets a write-capable worker.
pub(crate) fn worker_args(config: &ServerConfig, options: &ServerOptions) -> Vec<String> {
    let mut args = Vec::new();
    if !options.vault.is_empty() {
        args.push("--vault".to_string());
        args.push(options.vault.clone());
    }
    args.push("mcp".to_string());
    if desk_requires_write(config) {
        args.push("--allow-write".to_string());
    }
    args
}

/// Per-call timeout of the backend `alias`: the profile's `call_timeout`, else
/// 120 s for desk (document tools run long), else the broker default.
pub(crate) fn call_timeout(alias: &str, options: &ServerOptions) -> Duration {
    let default = if alias == SERVER_DESK {
        DESK_DEFAULT_CALL_TIMEOUT_SECS
    } else {
        DEFAULT_CALL_TIMEOUT_SECS
    };
    Duration::from_secs(options.call_timeout.unwrap_or(default))
}

/// Migration warnings of a profile that still declares a foreign server `desk`.
pub(crate) fn migration_warnings(profile: &Profile) -> impl Iterator<Item = &str> {
    profile
        .warnings
        .iter()
        .map(String::as_str)
        .filter(|warning| warning.starts_with(DESK_MIGRATION_WARNING_PREFIX))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg(allow: &[&str], deny: &[&str]) -> ServerConfig {
        ServerConfig {
            enabled: true,
            tools_allow: allow.iter().map(|tool| (*tool).to_string()).collect(),
            tools_deny: deny.iter().map(|tool| (*tool).to_string()).collect(),
            ..ServerConfig::default()
        }
    }

    fn vault(path: &str) -> ServerOptions {
        ServerOptions {
            call_timeout: None,
            vault: path.to_string(),
        }
    }

    #[test]
    fn read_only_allowlist_spawns_plain_mcp() {
        let args = worker_args(
            &cfg(&["desk_status", "desk_search"], &[]),
            &ServerOptions::default(),
        );
        assert_eq!(args, ["mcp"]);
    }

    #[test]
    fn write_allowlist_adds_allow_write_after_mcp() {
        let args = worker_args(
            &cfg(&["desk_status", "desk_ingest"], &[]),
            &ServerOptions::default(),
        );
        assert_eq!(args, ["mcp", "--allow-write"]);
    }

    #[test]
    fn a_write_tool_denied_again_does_not_add_allow_write() {
        let args = worker_args(
            &cfg(&["desk_ingest"], &["desk_ingest"]),
            &ServerOptions::default(),
        );
        assert_eq!(args, ["mcp"]);
    }

    #[test]
    fn vault_is_a_global_flag_before_the_subcommand() {
        assert_eq!(
            worker_args(&cfg(&["desk_status"], &[]), &vault("/v")),
            ["--vault", "/v", "mcp"]
        );
        assert_eq!(
            worker_args(&cfg(&["desk_ingest"], &[]), &vault("/v")),
            ["--vault", "/v", "mcp", "--allow-write"]
        );
    }

    #[test]
    fn default_timeouts_fit_document_tools_and_other_backends() {
        assert_eq!(
            call_timeout(SERVER_DESK, &ServerOptions::default()),
            Duration::from_secs(120)
        );
        assert_eq!(
            call_timeout("operate", &ServerOptions::default()),
            Duration::from_secs(30)
        );
        assert_eq!(
            call_timeout("vault", &ServerOptions::default()),
            Duration::from_secs(30)
        );
    }

    #[test]
    fn profile_call_timeout_overrides_the_default() {
        let options = ServerOptions {
            call_timeout: Some(45),
            vault: String::new(),
        };
        assert_eq!(call_timeout(SERVER_DESK, &options), Duration::from_secs(45));
        assert_eq!(call_timeout("operate", &options), Duration::from_secs(45));
    }

    #[test]
    fn only_desk_migration_warnings_are_selected() {
        let profile = symbrain_policy::profile::parse::parse(
            "mig",
            r#"
[profile]
name = "mig"

[servers.desk]
enabled = true
command = "symdesk"
args = ["mcp"]
access = "read"
"#,
        )
        .expect("legacy profile loads");
        let selected: Vec<&str> = migration_warnings(&profile).collect();
        assert_eq!(selected.len(), 1, "{:?}", profile.warnings);
        assert!(selected[0].starts_with(DESK_MIGRATION_WARNING_PREFIX));
    }
}
