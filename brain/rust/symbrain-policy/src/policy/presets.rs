//! In-repo maintained tool universes and mode presets.

use crate::constants::{
    MEMORY_MODE_READ_ONLY, MEMORY_MODE_READ_WRITE, SERVER_DESK, SERVER_MEMORY, SERVER_OPERATE,
    SERVER_SCOPE, SERVER_USAGE, SERVER_VAULT, VAULT_MODE_FULL, VAULT_MODE_OFF,
    VAULT_MODE_REQUEST_ONLY,
};
use crate::error::PolicyError;

/// Vault tools exposed under the `request_only` preset.
pub const VAULT_TOOLS_REQUEST_ONLY: &[&str] =
    &["request_credential", "generate_password", "health"];

/// Vault tools exposed under the `full` preset.
pub const VAULT_TOOLS_FULL: &[&str] = &[
    "find_entries",
    "generate_password",
    "get_entry",
    "get_entry_metadata",
    "health",
    "request_credential",
    "set_entry_field",
    "symaira_audit_self",
    "symaira_search",
    "symaira_whoami",
];

/// Memory tools exposed under the `read_only` preset.
pub const MEMORY_TOOLS_READ_ONLY: &[&str] = &[
    "entity_list",
    "entity_resolve",
    "graph_neighbors",
    "memory_get",
    "memory_list",
    "memory_search",
];

/// Memory tools exposed under the `read_write` preset.
pub const MEMORY_TOOLS_READ_WRITE: &[&str] = &[
    "entity_list",
    "entity_relate",
    "entity_resolve",
    "graph_neighbors",
    "memory_get",
    "memory_list",
    "memory_search",
    "memory_set",
];

/// Usage tools exposed by the usage server.
pub const USAGE_TOOLS: &[&str] = &["get_ai_usage"];

/// Activity tools that require explicit profile allowlists (not part of default presets).
pub const OPERATE_TOOLS: &[&str] = &["version", "permissions_status", "get_policy"];
pub const SCOPE_TOOLS: &[&str] = &[
    "scan",
    "ports_list",
    "ports_suggest",
    "mcp_list",
    "mcp_health",
    "daemons_list",
    "conflicts",
];

pub const ACTIVITY_TOOLS: &[&str] = &["activity_get", "activity_search", "activity_status"];

/// Desk tools as exposed by the gateway (`desk` alias), read class: the recorded
/// read-only catalog of `symdesk mcp` plus its read-only declared additions, with
/// `vault_health` exposed as `desk_vault_health`. Pinned by `desk_universe_v2.json`.
pub const DESK_TOOLS_READ: &[&str] = &[
    "desk_ask",
    "desk_backlinks",
    "desk_dataset_describe",
    "desk_dataset_list",
    "desk_dataset_query",
    "desk_diagram",
    "desk_docs",
    "desk_ingest_jobs",
    "desk_ls",
    "desk_props",
    "desk_read_result",
    "desk_related",
    "desk_rules_list",
    "desk_search",
    "desk_status",
    "desk_transform",
    "desk_vault_health",
    "docs_review",
    "docs_similar",
    "list_documents",
    "list_jobs",
    "list_rules",
    "meeting_get",
    "meeting_list",
    "notebook_ask",
    "notebook_get",
    "notebook_list",
    "room_artifact_list",
    "room_journal_tail",
    "room_run_wait",
    "room_status",
    "search_documents",
    "vault_timeline",
];

/// `vault_timeline` lies in the `vault_` namespace. Only the `vault` alias takes
/// the `vault_` prefix (`symbrain-catalog`); desk names are never prefixed, and
/// `symbrain-catalog/tests/desk_namespace_tests.rs` pins that a vault child
/// `timeline` would collide with it. Keep that rule when adding prefixes.
///
/// Every desk tool the gateway knows: the read class plus the write class (the rest
/// of the 57-tool write catalog and the write additions). `symdesk mcp` lists the
/// write class only with `--allow-write`.
pub const DESK_TOOLS: &[&str] = &[
    "add_rule",
    "delete_rule",
    "desk_ask",
    "desk_asset_store",
    "desk_autofill",
    "desk_backlinks",
    "desk_clip",
    "desk_dataset_describe",
    "desk_dataset_list",
    "desk_dataset_query",
    "desk_dataset_sync",
    "desk_diagram",
    "desk_docs",
    "desk_export",
    "desk_ingest",
    "desk_ingest_jobs",
    "desk_ingest_reocr",
    "desk_ingest_retry",
    "desk_ls",
    "desk_merge_pdf",
    "desk_note_new",
    "desk_props",
    "desk_read_result",
    "desk_related",
    "desk_rotate_pdf",
    "desk_rules_add",
    "desk_rules_delete",
    "desk_rules_list",
    "desk_rules_update",
    "desk_search",
    "desk_split_pdf",
    "desk_status",
    "desk_transform",
    "desk_undo_task",
    "desk_vault_health",
    "doc_set_status",
    "docs_review",
    "docs_similar",
    "import_paperless",
    "ingest_file",
    "list_documents",
    "list_jobs",
    "list_rules",
    "meeting_get",
    "meeting_list",
    "merge_pdf",
    "notebook_add_source",
    "notebook_ask",
    "notebook_create",
    "notebook_get",
    "notebook_list",
    "notebook_remove_source",
    "reocr",
    "retry_job",
    "room_artifact_link",
    "room_artifact_list",
    "room_checkpoint_request",
    "room_journal_tail",
    "room_note_post",
    "room_run_request",
    "room_run_wait",
    "room_status",
    "rotate_pdf",
    "search_documents",
    "split_pdf",
    "vault_timeline",
];

/// Returns the maximal versioned tool universe this crate knows for `alias`.
#[must_use]
pub fn universe_for(alias: &str) -> Option<&'static [&'static str]> {
    match alias {
        SERVER_VAULT => Some(VAULT_TOOLS_FULL),
        SERVER_MEMORY => Some(MEMORY_TOOLS_READ_WRITE),
        SERVER_USAGE => Some(USAGE_TOOLS),
        SERVER_OPERATE => Some(OPERATE_TOOLS),
        SERVER_SCOPE => Some(SCOPE_TOOLS),
        SERVER_DESK => Some(DESK_TOOLS),
        _ => None,
    }
}

/// Returns a copy of the maximal versioned tool list for `alias`.
///
/// Returns an empty vector for `skills`, which has no bounded preset universe.
#[must_use]
pub fn known_tools(alias: &str) -> Vec<String> {
    universe_for(alias)
        .map(|tools| tools.iter().map(|&s| s.to_string()).collect())
        .unwrap_or_default()
}

/// Returns the static preset slice for `alias` and `mode` if recognized.
#[must_use]
pub fn preset_for_mode(alias: &str, mode: &str) -> Option<&'static [&'static str]> {
    match alias {
        SERVER_VAULT => match mode {
            VAULT_MODE_REQUEST_ONLY => Some(VAULT_TOOLS_REQUEST_ONLY),
            VAULT_MODE_FULL => Some(VAULT_TOOLS_FULL),
            VAULT_MODE_OFF => Some(&[]),
            _ => None,
        },
        SERVER_MEMORY => match mode {
            MEMORY_MODE_READ_ONLY => Some(MEMORY_TOOLS_READ_ONLY),
            MEMORY_MODE_READ_WRITE => Some(MEMORY_TOOLS_READ_WRITE),
            _ => None,
        },
        _ => None,
    }
}

/// Returns the versioned tool list for a given server and mode combination.
///
/// # Errors
///
/// Returns [`PolicyError::NoPreset`] if the combination is unrecognized.
pub fn preset_tools(alias: &str, mode: &str) -> Result<Vec<String>, PolicyError> {
    preset_for_mode(alias, mode)
        .map(|tools| tools.iter().map(|&s| s.to_string()).collect())
        .ok_or_else(|| PolicyError::NoPreset {
            server: alias.to_string(),
            mode: mode.to_string(),
        })
}
