#![deny(unsafe_code)]

//! The single `symaira` executable. Frozen `symdesk`, `symbrain` and
//! `symroom` test binaries are unchanged; a release archive installs those
//! names as symlinks here and gets one deprecation line on stderr.

use std::{
    ffi::OsString,
    io::{self, Write},
    path::Path,
    process::ExitCode,
};

use symdesk_cli::Program;

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().collect();
    let invoked_as = args
        .first()
        .and_then(|arg| Path::new(arg).file_name())
        .and_then(|name| name.to_str())
        .unwrap_or_default();

    match invoked_as {
        "symdesk" => {
            notice("symdesk", "\"symaira\" (see symaira help)");
            document(Program::Symdesk, &args)
        }
        "symbrain" => {
            notice("symbrain", "\"symaira agents\"");
            agents(&args)
        }
        "symroom" => {
            notice("symroom", "\"symaira room\"");
            room(&args)
        }
        _ => {
            let mut rest: Vec<OsString> = args.iter().skip(1).cloned().collect();
            if rest.first().is_some_and(|arg| arg == "agents") {
                rest.remove(0);
                agents_from(&rest)
            } else {
                document(Program::Symaira, &args)
            }
        }
    }
}

/// Exactly one stderr line for an alias invocation, never on stdout. MCP
/// clients keep a pure JSON-RPC stdout stream.
fn notice(old: &str, replacement: &str) {
    let _ = writeln!(
        io::stderr(),
        "symaira: \"{old}\" is deprecated and will be removed in the next release; use {replacement}."
    );
}

fn document(program: Program, args: &[OsString]) -> ExitCode {
    let mut stdout = io::stdout();
    let mut stderr = io::stderr();
    symdesk_cli::run(program, args, &mut stdout, &mut stderr)
}

/// Drops the process name (and a leading `agents` token for an alias call).
/// Brain's own parser sees exactly the vector `symbrain` would have received,
/// including `vault_admin::run`'s use of argument 1 as the action.
fn agents(args: &[OsString]) -> ExitCode {
    let mut rest: Vec<OsString> = args.iter().skip(1).cloned().collect();
    if rest.first().is_some_and(|arg| arg == "agents") {
        rest.remove(0);
    }
    agents_from(&rest)
}

fn agents_from(args: &[OsString]) -> ExitCode {
    ExitCode::from(symbrain_cli::run_stdio(args))
}

fn room(args: &[OsString]) -> ExitCode {
    symroom_cli::run(args.iter().cloned())
}
