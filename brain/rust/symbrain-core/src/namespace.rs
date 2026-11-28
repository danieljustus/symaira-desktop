//! Process-wide namespace selection for Brain state and server identity.
//!
//! Frozen `symbrain` test binaries keep `$XDG_*_HOME/symbrain`. The `symaira`
//! program uses `$XDG_CONFIG_HOME/symaira/agents` and
//! `$XDG_DATA_HOME/symaira/agents`; the MCP gateway announces itself as
//! `symaira` only when invoked directly (aliases keep their recorded name).

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

static UNIFIED_LAYOUT: AtomicBool = AtomicBool::new(false);
static UNIFIED_IDENTITY: AtomicBool = AtomicBool::new(false);
static FALLBACK: AtomicBool = AtomicBool::new(false);

/// Switches XDG state resolution. Aliases of `symaira` also use this layout.
pub fn set_unified_layout() {
    UNIFIED_LAYOUT.store(true, Ordering::Relaxed);
}

/// Switches the MCP server identity; only direct `symaira agents` calls do.
pub fn set_unified_identity() {
    UNIFIED_IDENTITY.store(true, Ordering::Relaxed);
}

#[must_use]
pub fn unified_layout() -> bool {
    UNIFIED_LAYOUT.load(Ordering::Relaxed)
}

/// A failed one-time layout copy keeps this process on the untouched legacy
/// `symbrain` roots (including the memory DB) instead of creating a split store.
pub fn set_legacy_fallback() {
    FALLBACK.store(true, Ordering::Relaxed);
}

/// True when this process must use the legacy state roots.
#[must_use]
pub fn legacy_fallback() -> bool {
    FALLBACK.load(Ordering::Relaxed)
}

/// Directory components below an XDG base home.
#[must_use]
pub fn dir() -> PathBuf {
    if unified_layout() && !legacy_fallback() {
        PathBuf::from("symaira").join("agents")
    } else {
        PathBuf::from("symbrain")
    }
}

/// `serverInfo.name` of the gateway in this process.
#[must_use]
pub fn server_name() -> &'static str {
    if UNIFIED_IDENTITY.load(Ordering::Relaxed) {
        "symaira"
    } else {
        "symbrain"
    }
}
