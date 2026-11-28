//! One-shot test hook: mutate a live WAL database exactly after the `.db`
//! file of a group was copied, simulating a concurrent checkpoint.
//!
//! Production code never sees this module (`#[cfg(test)]`). The hook proves
//! that the group-stability retry, not a lucky copy order, protects the copy.

use std::ffi::OsStr;
use std::path::Path;
use std::sync::Mutex;

type Hook = Box<dyn FnOnce() + Send>;

static PENDING: Mutex<Option<Hook>> = Mutex::new(None);

/// Arms the next `.db` copy with a mutation.
pub(crate) fn arm(hook: Hook) {
    *PENDING.lock().unwrap() = Some(hook);
}

/// Called by the copy walker after a `.db` file was copied.
pub(crate) fn after_db_copy(path: &Path) {
    if path.extension() != Some(OsStr::new("db")) {
        return;
    }
    let hook = PENDING.lock().unwrap().take();
    if let Some(hook) = hook {
        hook();
    }
}
