//! One-shot memory config: global TOML, project TOML, then typed environment.
//!
//! The loader and its schema live in `symbrain_core::memory_config`; this file
//! maps the applied settings onto the CLI's typed `Config`. The shipped CLI
//! discards the entire merged config on any loader error. In particular,
//! invalid unrelated known fields also discard a database override.

use std::ffi::OsString;

use symbrain_core::memory_config::{self, Entry, Setting};

#[allow(clippy::struct_excessive_bools)] // Independent switches of the shipped config.
pub(super) struct Config {
    pub database: OsString,
    pub ollama_url: String,
    pub ollama_model: String,
    pub prefilter: bool,
    pub conflict_enabled: bool,
    pub conflict_contradiction: f64,
    pub conflict_near_dup: f64,
    pub conflict_max_candidates: i64,
    pub conflict_llm_provider: String,
    pub conflict_llm_model: String,
    pub conflict_llm_url: String,
    pub quantize_binary: bool,
    pub jwt_secret: String,
    pub jwt_secret_path: String,
    pub require_profile: bool,
    pub trusted_proxies: Vec<String>,
    pub audit_log_enabled: bool,
    pub working_ttl: String,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            database: OsString::new(),
            ollama_url: "http://localhost:11434/api/embeddings".to_owned(),
            ollama_model: "nomic-embed-text".to_owned(),
            prefilter: false,
            conflict_enabled: true,
            conflict_contradiction: 0.80,
            conflict_near_dup: 0.95,
            conflict_max_candidates: 10,
            conflict_llm_provider: String::new(),
            conflict_llm_model: String::new(),
            conflict_llm_url: String::new(),
            quantize_binary: false,
            jwt_secret: String::new(),
            jwt_secret_path: String::new(),
            require_profile: false,
            trusted_proxies: Vec::new(),
            audit_log_enabled: true,
            working_ttl: "24h".to_owned(),
        }
    }
}

pub(super) fn load() -> &'static Config {
    // Go configkit caches the first Load result, including errors. Routing,
    // database resolution and embedding generation must share one snapshot;
    // the snapshot itself lives in symbrain-core so embedders see the same one.
    static CONFIG: std::sync::OnceLock<Config> = std::sync::OnceLock::new();
    CONFIG.get_or_init(|| from_entries(memory_config::snapshot().unwrap_or_default()))
}

fn from_entries(entries: &[Entry]) -> Config {
    let mut config = Config::default();
    for entry in entries {
        match &entry.setting {
            Setting::List(list) => {
                if entry.path == "security.trusted_proxies" {
                    config.trusted_proxies.clone_from(list);
                }
            }
            Setting::Scalar(text) => {
                if entry.path == "database.path" {
                    config.database = entry.os_value();
                } else {
                    apply(&mut config, entry.path, text);
                }
            }
        }
    }
    config
}

fn apply(config: &mut Config, path: &str, value: &str) {
    match path {
        "database.path" => config.database = OsString::from(value),
        "ollama.url" => value.clone_into(&mut config.ollama_url),
        "ollama.model" => value.clone_into(&mut config.ollama_model),
        "hybrid_search.prefilter_enabled" => {
            config.prefilter = memory_config::parse_bool(value).unwrap_or(false);
        }
        "jwt.secret" => value.clone_into(&mut config.jwt_secret),
        "jwt.secret_path" => value.clone_into(&mut config.jwt_secret_path),
        "security.require_profile" => {
            config.require_profile = memory_config::parse_bool(value).unwrap_or(false);
        }
        "retention.audit_log_enabled" => {
            config.audit_log_enabled = memory_config::parse_bool(value).unwrap_or(true);
        }
        "working_memory.ttl" => value.clone_into(&mut config.working_ttl),
        "conflict.enabled" => {
            config.conflict_enabled = memory_config::parse_bool(value).unwrap_or(true);
        }
        "hybrid_search.quantize_to_binary" => {
            config.quantize_binary = memory_config::parse_bool(value).unwrap_or(false);
        }
        "conflict.contradiction_threshold" => {
            config.conflict_contradiction = value.parse().unwrap_or(config.conflict_contradiction);
        }
        "conflict.near_dup_threshold" => {
            config.conflict_near_dup = value.parse().unwrap_or(config.conflict_near_dup);
        }
        "conflict.max_candidates" => {
            config.conflict_max_candidates =
                value.parse().unwrap_or(config.conflict_max_candidates);
        }
        "conflict.llm_provider" => value.clone_into(&mut config.conflict_llm_provider),
        "conflict.llm_model" => value.clone_into(&mut config.conflict_llm_model),
        "conflict.llm_url" => value.clone_into(&mut config.conflict_llm_url),
        _ => {}
    }
}

#[cfg(test)]
mod tests;
