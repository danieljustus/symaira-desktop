//! Process-wide XDG namespace selection.
//!
//! The frozen `symdesk` test binary keeps writing `$XDG_*_HOME/symdesk`.
//! The `symaira` program (including its hidden `symdesk`/`symbrain` aliases,
//! which are the same binary) uses `$XDG_*_HOME/symaira`. Cache stays at the
//! old stem in v0.17.0: it is derived and deliberately not migrated.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};

static UNIFIED: AtomicBool = AtomicBool::new(false);
static FALLBACK: AtomicBool = AtomicBool::new(false);

/// Called once at process entry, before any state resolution.
pub fn set_unified() {
    UNIFIED.store(true, Ordering::Relaxed);
}

/// True when this process is the unified `symaira` program.
#[must_use]
pub fn unified() -> bool {
    UNIFIED.load(Ordering::Relaxed)
}

/// A failed one-time copy keeps this process on the untouched legacy roots;
/// no command is bricked and no half-migrated state is written.
pub fn set_legacy_fallback() {
    FALLBACK.store(true, Ordering::Relaxed);
}

/// True when this process must use the legacy state roots.
#[must_use]
pub fn legacy_fallback() -> bool {
    FALLBACK.load(Ordering::Relaxed)
}

/// Directory component under config/data homes for document state.
#[must_use]
pub fn dir_name() -> &'static str {
    if unified() && !legacy_fallback() {
        "symaira"
    } else {
        "symdesk"
    }
}

/// Legacy directories that a `symaira` run leaves behind, for `doctor`.
#[must_use]
pub fn legacy_dirs(environment: &BTreeMap<String, String>) -> Vec<PathBuf> {
    if !unified() {
        return Vec::new();
    }
    [
        super::config::resolve_config_home(environment),
        super::config::resolve_data_home(environment),
    ]
    .into_iter()
    .flat_map(|base| ["symdesk", "symbrain"].map(|name| PathBuf::from(&base).join(name)))
    .filter(|path| path.is_dir())
    .collect()
}
