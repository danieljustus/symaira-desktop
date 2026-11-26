#![deny(unsafe_code)]

//! Thin entry point for the frozen `symdesk` test binary. All CLI behaviour
//! lives in the library so the unified `symaira` binary can reuse it.

use std::{ffi::OsString, io, process::ExitCode};

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().collect();
    let mut stdout = io::stdout();
    let mut stderr = io::stderr();
    symdesk_cli::run(
        symdesk_cli::Program::Symdesk,
        &args,
        &mut stdout,
        &mut stderr,
    )
}
