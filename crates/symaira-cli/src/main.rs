#![deny(unsafe_code)]

//! The single `symaira` executable. Frozen `symdesk`, `symbrain` and
//! `symroom` test binaries are unchanged; a release archive installs those
//! names as symlinks here and gets one deprecation line on stderr.

use std::{
    ffi::OsString,
    io::{self, Write},
    path::{Path, PathBuf},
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

    // One binary, one layout: aliases use the new paths too. The frozen thin
    // test binaries never enter this entrypoint and keep their old paths.
    symdesk_core::namespace::set_unified();
    symbrain_core::namespace::set_unified_layout();
    // The gateway's MCP identity changes only for a direct `symaira agents`
    // call; the `symbrain` alias keeps its recorded serverInfo name.
    if invoked_as != "symbrain" {
        symbrain_core::namespace::set_unified_identity();
    }
    let state = needs_state(&args);
    // One stderr line for an alias; a direct invocation with legacy variables
    // gets one env notice. Informational calls are exempt from both.
    if invoked_as == "symaira" && state {
        notice_legacy_env();
    }

    // The layout copy is synchronous: state commands must never create roots
    // under the new layout while a copy is still running.
    let copy = state.then(start_layout_copy).flatten();
    if let Some(Err(error)) = &copy {
        symdesk_core::namespace::set_legacy_fallback();
        symbrain_core::namespace::set_legacy_fallback();
        message(&format!(
            "one-time state layout copy failed: {error}; continuing on the old paths (legacy state was left untouched; the copy is retried on the next run)"
        ));
    }

    let code = match invoked_as {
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
    };
    if let Some(Ok(symaira_cutover::Outcome::Created { files, .. })) = &copy
        && invoked_as == "symaira"
    {
        message(&format!(
            "copied {files} state files into the symaira layout; old directories were left untouched"
        ));
    }
    code
}

/// Commands that never read or write state must not trigger a copy.
fn needs_state(args: &[OsString]) -> bool {
    let words: Vec<_> = args.iter().skip(1).collect();
    let informational = |word: Option<&&OsString>| {
        word.is_some_and(|word| {
            matches!(
                word.to_string_lossy().as_ref(),
                "help" | "--help" | "-h" | "version" | "--version" | "-V" | "completion"
            )
        })
    };
    if informational(words.first()) {
        return false;
    }
    if words
        .first()
        .is_some_and(|word| word.as_os_str() == "agents")
    {
        return !informational(words.get(1));
    }
    true
}

/// Legacy roots are copied into the unified configuration/data locations once.
/// Caches are derived and stay where they are.
fn start_layout_copy() -> Option<io::Result<symaira_cutover::Outcome>> {
    use symaira_cutover::migration::Pair;
    let homes = symaira_cutover::Homes::from_env()?;
    let pair = |label, from: PathBuf, to: PathBuf| Pair { label, from, to };
    let pairs = vec![
        pair(
            "config",
            homes.config.join("symdesk"),
            homes.config.join("symaira"),
        ),
        pair(
            "data",
            homes.data.join("symdesk"),
            homes.data.join("symaira"),
        ),
        pair(
            "agents-config",
            homes.config.join("symbrain"),
            homes.config.join("symaira").join("agents"),
        ),
        pair(
            "agents-data",
            homes.data.join("symbrain"),
            homes.data.join("symaira").join("agents"),
        ),
    ];
    Some(symaira_cutover::migration::ensure(
        "symaira-layout",
        &pairs,
        &homes.store(),
    ))
}

/// One deprecation line per process for legacy user-facing variables. It goes
/// to stderr, so MCP stdout remains a pure JSON-RPC stream.
fn notice_legacy_env() {
    let mut found: Vec<String> = std::env::vars_os()
        .filter_map(|(name, _)| {
            let name = name.to_str()?;
            (symdesk_core::env_alias::needs_notice(name)
                || symbrain_core::env_alias::needs_notice(name))
            .then(|| name.to_owned())
        })
        .collect();
    found.sort();
    found.dedup();
    if found.is_empty() {
        return;
    }
    let _ = writeln!(
        io::stderr(),
        "symaira: legacy environment variables {} are deprecated; use SYMAIRA_* / SYMAIRA_AGENTS_* replacements (old names are read through v0.17.x).",
        found.join(", ")
    );
}

/// Generic stderr diagnostic, never stdout (MCP purity).
fn message(text: &str) {
    let _ = writeln!(io::stderr(), "symaira: {text}");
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
