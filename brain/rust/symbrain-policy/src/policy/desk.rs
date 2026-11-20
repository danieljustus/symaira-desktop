//! Symaira Desktop's document tools behind the core `desk` alias.
//!
//! Desktop's `symdesk mcp` is spawned as a bundled worker. Its tool names are the
//! gateway-side names, except that its `vault_health` is exposed as
//! `desk_vault_health`: the credential vault owns `vault_health`.

use crate::policy::presets::{DESK_TOOLS, DESK_TOOLS_READ};
use crate::profile::ServerConfig;

/// Default per-call timeout of the desk worker, in seconds. Document tools (ask
/// with a local model, ingest, PDF operations) legitimately run for minutes.
pub const DESK_DEFAULT_CALL_TIMEOUT_SECS: u64 = 120;

/// Start of the stderr warning for a profile that still declares a foreign server
/// named `desk`. The alias now means the bundled worker; the foreign transport is
/// ignored.
pub const DESK_MIGRATION_WARNING_PREFIX: &str = "servers.desk: a foreign server named \"desk\"";

/// Start of the warning for a `tools_allow` entry of `desk` that names no desk
/// tool. The entry stays in the profile but exposes nothing; the warning is
/// printed once per name.
pub const DESK_ALLOW_WARNING_PREFIX: &str = "servers.desk: tools_allow entry";

/// The warning for one `tools_allow` entry of `desk` outside the desk universe.
#[must_use]
pub fn desk_unknown_allow_warning(name: &str) -> String {
    format!(
        "{DESK_ALLOW_WARNING_PREFIX} \"{name}\" is not a desk tool; it is ignored (desk tools are listed by their gateway-side names)"
    )
}

/// The gateway-side name of a Desktop tool (its name in `tools/list`).
#[must_use]
pub fn desk_exposed_name(child: &str) -> String {
    if child == "vault_health" {
        "desk_vault_health".to_string()
    } else {
        child.to_string()
    }
}

/// Whether a gateway-side desk tool changes state (in the universe, not read).
#[must_use]
pub fn desk_is_write(exposed: &str) -> bool {
    DESK_TOOLS.contains(&exposed) && !DESK_TOOLS_READ.contains(&exposed)
}

/// Whether the effective allowlist names a write-class tool. Only then the worker
/// starts with `--allow-write`; a read-only allowlist never passes it.
#[must_use]
pub fn desk_requires_write(cfg: &ServerConfig) -> bool {
    cfg.tools_allow
        .iter()
        .any(|tool| desk_is_write(tool) && !cfg.tools_deny.contains(tool))
}
