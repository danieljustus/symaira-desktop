//! Spawn a binary that was just copied out of the build directory.
//!
//! A test that copies `CARGO_BIN_EXE_*` (an isolated bundle, a managed core, a
//! relocated gateway) and then execs the copy races every other test thread in
//! the same binary: a thread that forks between the copy and the exec leaves
//! its child holding an inherited descriptor of the new file, and Linux refuses
//! to exec a file that is open for writing with `ETXTBSY` ("Text file busy",
//! `io::ErrorKind::ExecutableFileBusy`). The window is the microseconds until
//! that child execs its own program, so a short retry rides it out. Any other
//! error, and a busy file that stays busy, still fails the test.
//!
//! Each test binary includes this module and uses one of the three entry points,
//! so the other two are unused there.
#![allow(dead_code)]

use std::io;
use std::process::{Child, Command, ExitStatus, Output};
use std::time::Duration;

/// Retries of a busy exec; 50 × 20 ms is far past the fork-to-exec window.
const ATTEMPTS: u32 = 50;
const DELAY: Duration = Duration::from_millis(20);

fn retrying<T>(mut attempt: impl FnMut() -> io::Result<T>, action: &str) -> T {
    let mut tries = 0;
    loop {
        match attempt() {
            Err(error) if error.kind() == io::ErrorKind::ExecutableFileBusy && tries < ATTEMPTS => {
                tries += 1;
                std::thread::sleep(DELAY);
            }
            result => return result.unwrap_or_else(|error| panic!("{action}: {error}")),
        }
    }
}

/// [`Command::spawn`] with the ETXTBSY race retried.
pub fn spawn(command: &mut Command) -> Child {
    retrying(|| command.spawn(), "spawn")
}

/// [`Command::output`] with the ETXTBSY race retried.
pub fn output(command: &mut Command) -> Output {
    retrying(|| command.output(), "run")
}

/// [`Command::status`] with the ETXTBSY race retried.
pub fn status(command: &mut Command) -> ExitStatus {
    retrying(|| command.status(), "run")
}
