//! `from_entries`: how the ordered settings of the core loader map onto the
//! CLI's typed `Config` (review M-2). These pin the existing behaviour.

use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;

use symbrain_core::memory_config::{Entry, Setting};

use super::{Config, from_entries};

fn scalar(path: &'static str, value: &str) -> Entry {
    Entry {
        path,
        setting: Setting::Scalar(value.to_owned()),
        raw: None,
    }
}

fn from_environment(path: &'static str, raw: OsString) -> Entry {
    Entry {
        path,
        setting: Setting::Scalar(String::from_utf8_lossy(&raw.clone().into_vec()).into_owned()),
        raw: Some(raw),
    }
}

fn list(path: &'static str, values: &[&str]) -> Entry {
    Entry {
        path,
        setting: Setting::List(values.iter().map(|value| (*value).to_owned()).collect()),
        raw: None,
    }
}

#[test]
fn no_entries_yield_the_shipped_defaults() {
    let config = from_entries(&[]);
    let defaults = Config::default();
    assert!(config.database.is_empty());
    assert_eq!(config.ollama_url, "http://localhost:11434/api/embeddings");
    assert_eq!(config.ollama_model, "nomic-embed-text");
    assert!(config.conflict_enabled);
    assert!(config.audit_log_enabled);
    assert_eq!(config.working_ttl, "24h");
    assert!((config.conflict_near_dup - 0.95).abs() < f64::EPSILON);
    assert_eq!(
        config.conflict_max_candidates,
        defaults.conflict_max_candidates
    );
    assert_eq!(config.trusted_proxies, [] as [std::string::String; 0]);
}

#[test]
fn later_entries_override_earlier_ones() {
    // The loader orders global TOML, project TOML, then environment.
    let config = from_entries(&[
        scalar("ollama.model", "global-model"),
        scalar("ollama.model", "project-model"),
        scalar("ollama.model", "env-model"),
        scalar("retention.audit_log_enabled", "false"),
        scalar("retention.audit_log_enabled", "true"),
        scalar("working_memory.ttl", "1h"),
    ]);
    assert_eq!(config.ollama_model, "env-model");
    assert!(config.audit_log_enabled, "the last bool wins");
    assert_eq!(config.working_ttl, "1h");
}

#[test]
fn typed_scalars_are_parsed_and_malformed_ones_keep_the_default() {
    let config = from_entries(&[
        scalar("hybrid_search.prefilter_enabled", "true"),
        scalar("hybrid_search.quantize_to_binary", "true"),
        scalar("security.require_profile", "true"),
        scalar("conflict.enabled", "false"),
        scalar("conflict.contradiction_threshold", "0.5"),
        scalar("conflict.near_dup_threshold", "not-a-number"),
        scalar("conflict.max_candidates", "25"),
        scalar("conflict.llm_provider", "ollama"),
        scalar("conflict.llm_model", "m"),
        scalar("conflict.llm_url", "http://llm"),
        scalar("jwt.secret", "s"),
        scalar("jwt.secret_path", "/p"),
    ]);
    assert!(config.prefilter && config.quantize_binary && config.require_profile);
    assert!(!config.conflict_enabled);
    assert!((config.conflict_contradiction - 0.5).abs() < f64::EPSILON);
    assert!(
        (config.conflict_near_dup - 0.95).abs() < f64::EPSILON,
        "unparsable float keeps the default"
    );
    assert_eq!(config.conflict_max_candidates, 25);
    assert_eq!(
        (
            config.conflict_llm_provider.as_str(),
            config.conflict_llm_model.as_str(),
            config.conflict_llm_url.as_str()
        ),
        ("ollama", "m", "http://llm")
    );
    assert_eq!(
        (config.jwt_secret.as_str(), config.jwt_secret_path.as_str()),
        ("s", "/p")
    );
}

#[test]
fn trusted_proxies_take_the_last_list_and_scalars_for_that_path_are_ignored() {
    let config = from_entries(&[
        list("security.trusted_proxies", &["10.0.0.0/8"]),
        list("security.trusted_proxies", &["192.168.0.1", "::1"]),
    ]);
    assert_eq!(config.trusted_proxies, vec!["192.168.0.1", "::1"]);

    let config = from_entries(&[
        list("security.trusted_proxies", &["10.0.0.0/8"]),
        scalar("security.trusted_proxies", "ignored"),
    ]);
    assert_eq!(config.trusted_proxies, vec!["10.0.0.0/8"]);
}

#[test]
fn the_database_keeps_raw_environment_bytes_but_toml_goes_through_text() {
    let raw = OsString::from_vec(b"/data/\xff.db".to_vec());
    let config = from_entries(&[
        scalar("database.path", "/from-toml.db"),
        from_environment("database.path", raw.clone()),
    ]);
    assert_eq!(config.database, raw, "env bytes are not lossy-converted");

    let config = from_entries(&[scalar("database.path", "/from-toml.db")]);
    assert_eq!(config.database, OsString::from("/from-toml.db"));
}

#[test]
fn unknown_paths_are_ignored() {
    let config = from_entries(&[
        scalar("future.setting", "x"),
        scalar("ollama.url", "http://o"),
    ]);
    assert_eq!(config.ollama_url, "http://o");
    assert!(config.database.is_empty());
}
