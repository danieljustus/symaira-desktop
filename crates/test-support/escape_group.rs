//! A helper shell that leaves the OCR child's process group and keeps its output
//! pipes open, for the tests around `symdesk_ingest::ocr::run_process`.
//!
//! The child leads a group of its own, so the group kill must reach everything
//! it started; a helper that left the group survives and holds the inherited
//! pipes, which is exactly the case the reader grace covers.
//!
//! `sh -c 'set -m; …'` alone does not leave the group on Linux: dash, its
//! `/bin/sh`, refuses job control without a terminal ("can't access tty; job
//! control turned off") and the background `sleep` stays in the child's group.
//! That holds only on macOS, where `/bin/sh` is bash. Bash honours `set -m` in a
//! script too, so it is asked first; where bash is not installed, `setsid` gives
//! the helper a session and group of its own.
//!
//! The helper is a file of its own because the quoting of the nested shells does
//! not survive inline use in one script.
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

/// Writes `<dir>/escape.sh`: it starts a `sleep` of `seconds` in a process group
/// of its own, records the `sleep`'s pid in `<dir>/<pid_file>` and waits for it,
/// so the caller's pipes stay open until the test removes the `sleep`.
pub fn install(dir: &Path, seconds: u32, pid_file: &str) -> PathBuf {
    let path = dir.join("escape.sh");
    let pid_file = dir.join(pid_file);
    let pid = pid_file.display();
    let script = format!(
        "#!/bin/sh\n\
         # A helper that leaves the OCR child's process group (see `escape_group`).\n\
         if command -v bash >/dev/null 2>&1; then\n\
           exec bash -c 'set -m; sleep {seconds} & echo $! > \"{pid}\"; wait'\n\
         fi\n\
         exec setsid sh -c 'sleep {seconds} & echo $! > \"{pid}\"; wait'\n"
    );
    fs::write(&path, script).expect("escape helper");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755))
        .expect("escape helper executable");
    path
}
