//! `symdesk memory status`: which memory backend Desktop would use next
//! (plan P4, `docs/one-core/k1-memory.md` §11).
//!
//! The command did not exist in the Go oracle. It is declared in
//! `assets/cli-additions.json` (docs/rust-port/cli-additions.md) and intercepted
//! before the frozen Cobra front, which would answer `unknown command "memory"`.
//! `symdesk doctor` keeps its recorded `symmemory` line and hint (decision D3);
//! this command is where the embedded Brain store is reported, and the macOS
//! app reads its `--json` form.
//!
//! It reports what the next memory command would do, without doing it: the
//! same selection routine, stopped before the open
//! (`memory_port::predict_detailed`). The command performs no write (no schema
//! migration, no `chmod`, no file created, removed or changed: database, `-wal`,
//! `-shm` or directory) and never opens the user's database with SQLite, so the
//! app can call it whenever Discover opens: it reads the schema from a private
//! snapshot copy of the database and its `-wal` (plain reads, a `0700` directory
//! under `TMPDIR`, removed afterwards, at most 512 MiB), and where no snapshot
//! can be had it reports `unchecked` with a `schema_check` reason. The
//! prediction shares the existence check, Brain's own directory rule and the
//! schema refusals with the real selection and adds a
//! permission-based prediction of the write access Brain's open needs
//! (`memory_store::plan_open`); `schema_action` says what the first command
//! will do to the schema. If the database changes before that command, the
//! command may choose differently. The selection may run `symmemory version
//! --json` once to see whether the process backend is usable. No vault is
//! touched, so the command neither runs the pre-Rust backup gate nor needs a
//! vault. An unavailable backend is a normal answer (exit 0); only an invalid
//! `SYMDESK_MEMORY` value fails.
use std::{ffi::OsString, process::ExitCode};

use symdesk_core::compose::Resolver;
use symdesk_service::memory_port::{self, MemoryStatus};

use crate::{emit_error, write_go_json, write_stdout};

/// A parsed `symdesk [global flags] memory [status] [flags]`.
struct Invocation {
    /// `status` was named.
    status: bool,
    json: bool,
    output: String,
    help: bool,
    extra: usize,
}

struct UsageError {
    message: String,
    json: bool,
}

/// `Some` when `args` is `symdesk [global flags] memory ...`; anything else
/// (including a flag Cobra should reject before the command word) stays with
/// Cobra.
fn parse(args: &[OsString]) -> Option<Result<Invocation, UsageError>> {
    let words: Vec<&str> = args
        .iter()
        .skip(1)
        .map(|word| word.to_str())
        .collect::<Option<_>>()?;
    let mut inv = Invocation {
        status: false,
        json: false,
        output: String::new(),
        help: false,
        extra: 0,
    };
    let mut memory_seen = false;
    let mut terminator = false;
    let mut index = 0;
    while index < words.len() {
        let word = words[index];
        index += 1;
        if !terminator && memory_seen && word == "--" {
            terminator = true;
            continue;
        }
        if terminator || word == "-" || !word.starts_with('-') {
            if !memory_seen {
                if word != "memory" {
                    return None;
                }
                memory_seen = true;
            } else if !inv.status && inv.extra == 0 {
                if word == "status" {
                    inv.status = true;
                } else {
                    return Some(Err(UsageError {
                        message: format!("unknown command {word:?} for \"symdesk memory\""),
                        json: inv.json,
                    }));
                }
            } else {
                inv.extra += 1;
            }
            continue;
        }
        let (name, inline) = match word.split_once('=') {
            Some((name, value)) if word.starts_with("--") => (name, Some(value)),
            _ => (word, None),
        };
        let mut value = || -> Result<String, String> {
            if let Some(value) = inline {
                return Ok(value.to_owned());
            }
            let next = words
                .get(index)
                .ok_or_else(|| format!("flag needs an argument: {name}"))?;
            index += 1;
            Ok((*next).to_owned())
        };
        let known = match name {
            "--json" | "--help" | "-h" => {
                let on = match inline {
                    None | Some("true" | "1" | "t" | "T" | "TRUE" | "True") => true,
                    Some("false" | "0" | "f" | "F" | "FALSE" | "False") => false,
                    Some(other) => {
                        let shown = if name == "--json" {
                            "--json"
                        } else {
                            "-h, --help"
                        };
                        return memory_seen.then(|| {
                            Err(UsageError {
                                message: format!(
                                    "invalid argument {other:?} for \"{shown}\" flag: strconv.ParseBool: parsing {other:?}: invalid syntax"
                                ),
                                json: false,
                            })
                        });
                    }
                };
                if name == "--json" {
                    inv.json = on;
                } else {
                    inv.help = on;
                }
                true
            }
            "--output" | "--vault" => match value() {
                Ok(text) => {
                    if name == "--output" {
                        inv.output = text;
                    }
                    true
                }
                Err(message) => {
                    return memory_seen.then_some(Err(UsageError {
                        message,
                        json: inv.json,
                    }));
                }
            },
            _ => false,
        };
        if !known {
            if !memory_seen {
                return None;
            }
            let message = if word.starts_with("--") {
                format!("unknown flag: {name}")
            } else {
                let letter = word.chars().nth(1).unwrap_or('-');
                format!("unknown shorthand flag: '{letter}' in {word}")
            };
            return Some(Err(UsageError {
                message,
                json: inv.json,
            }));
        }
    }
    if !memory_seen {
        return None;
    }
    if !inv.status {
        // Like every Cobra group: no subcommand shows the group's help.
        inv.help = true;
    } else if inv.extra > 0 && !inv.help {
        return Some(Err(UsageError {
            message: format!("accepts 0 arg(s), received {}", inv.extra),
            json: inv.json,
        }));
    }
    Some(Ok(inv))
}

/// Runs before `cobra::front`.
pub fn intercept(args: &[OsString]) -> Option<ExitCode> {
    let inv = match parse(args)? {
        Ok(inv) => inv,
        Err(error) => return Some(emit_error(error.message, error.json)),
    };
    if inv.help {
        let mut topics = vec!["memory".to_owned()];
        if inv.status {
            topics.push("status".to_owned());
        }
        return Some(
            crate::help_cli::added_help(&topics)
                .expect("memory commands are declared in assets/cli-additions.json"),
        );
    }
    let output = inv.output.as_str();
    if !output.is_empty() && !matches!(output, "text" | "json" | "yaml") {
        return Some(emit_error(
            format!("invalid --output value {output:?} (want text|json|yaml)"),
            false,
        ));
    }
    let json = match output {
        "json" => true,
        "text" | "yaml" => false,
        _ => inv.json,
    };
    Some(status(json).unwrap_or_else(|message| emit_error(message, json)))
}

fn status(json: bool) -> Result<ExitCode, String> {
    let mode = memory_port::mode_from_env()?;
    let resolver = Resolver::from_environment().map_err(|error| error.to_string())?;
    let report = memory_port::status_at(mode, &resolver, None);
    if json {
        Ok(write_go_json(&report))
    } else {
        Ok(write_stdout(render_text(&report)))
    }
}

/// The text report: one backend line, then the facts behind it.
fn render_text(status: &MemoryStatus) -> String {
    let mut out = String::new();
    if status.available {
        out.push_str(&format!("memory: available ({})\n", status.backend));
    } else {
        out.push_str("memory: unavailable\n");
    }
    out.push_str(&format!("mode: {}\n", status.mode));
    out.push_str(&format!(
        "embedded backend: {}\n",
        if status.embedded_compiled {
            "built in"
        } else {
            "not built in"
        }
    ));
    match (&status.database_path, status.database_exists) {
        (Some(path), Some(true)) => out.push_str(&format!("database: {path} (exists)\n")),
        (Some(path), Some(false)) => out.push_str(&format!("database: {path} (not created yet)\n")),
        (Some(path), None) => out.push_str(&format!("database: {path} (cannot be inspected)\n")),
        (None, _) => out.push_str("database: none (no embedded backend in this build)\n"),
    }
    out.push_str(&format!("schema: {}\n", status.schema_state));
    if let Some(check) = status.schema_check {
        out.push_str(&format!("schema check: {check}\n"));
    }
    if status.schema_action != "none" {
        out.push_str(&format!("schema action: {}\n", status.schema_action));
    }
    out.push_str(&format!(
        "symmemory on PATH: {}\n",
        if status.process_tool { "yes" } else { "no" }
    ));
    if let Some(error) = &status.embedded_error {
        out.push_str(&format!("embedded error: {error}\n"));
    }
    if let Some(reason) = &status.reason {
        out.push_str(&format!("reason: {reason}\n"));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(words: &[&str]) -> Vec<OsString> {
        std::iter::once("symdesk")
            .chain(words.iter().copied())
            .map(OsString::from)
            .collect()
    }

    fn parsed(words: &[&str]) -> Option<Result<Invocation, UsageError>> {
        parse(&args(words))
    }

    #[test]
    fn only_the_memory_word_is_claimed() {
        assert!(parsed(&[]).is_none());
        assert!(parsed(&["ls"]).is_none());
        assert!(parsed(&["--json", "ls"]).is_none());
        assert!(parsed(&["--bogus", "memory", "status"]).is_none());
        let inv = parsed(&["--json", "memory", "status"])
            .unwrap()
            .ok()
            .unwrap();
        assert!(inv.status && inv.json && !inv.help);
    }

    #[test]
    fn a_bare_group_is_help_and_an_unknown_word_is_an_error() {
        let inv = parsed(&["memory"]).unwrap().ok().unwrap();
        assert!(inv.help && !inv.status);
        let error = parsed(&["memory", "frobnicate"]).unwrap().err().unwrap();
        assert_eq!(
            error.message,
            "unknown command \"frobnicate\" for \"symdesk memory\""
        );
        let error = parsed(&["memory", "status", "extra"])
            .unwrap()
            .err()
            .unwrap();
        assert_eq!(error.message, "accepts 0 arg(s), received 1");
    }

    #[test]
    fn output_and_vault_take_a_value_in_either_form() {
        let inv = parsed(&["memory", "status", "--output", "json", "--vault=/x"])
            .unwrap()
            .ok()
            .unwrap();
        assert_eq!(inv.output, "json");
        let error = parsed(&["memory", "status", "--output"])
            .unwrap()
            .err()
            .unwrap();
        assert_eq!(error.message, "flag needs an argument: --output");
        let error = parsed(&["memory", "status", "--nope"])
            .unwrap()
            .err()
            .unwrap();
        assert_eq!(error.message, "unknown flag: --nope");
    }
}
