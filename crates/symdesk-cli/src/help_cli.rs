//! Cobra's generated documents are release assets, captured from the real Go
//! process for every node of the frozen tree. They are not Clap templates.
//! Which document a command line asks for is decided by `crate::cobra`, which
//! also reproduces Cobra's flag parsing, never initializing a vault for help.
use std::{collections::BTreeMap, ffi::OsString, process::ExitCode, sync::OnceLock};

use serde::Deserialize;

#[derive(Deserialize)]
struct Documents {
    help: BTreeMap<String, String>,
    completion: BTreeMap<String, String>,
    root_usage: String,
}

fn documents() -> &'static Documents {
    static SYMDESK: OnceLock<Documents> = OnceLock::new();
    static SYMAIRA: OnceLock<Documents> = OnceLock::new();
    let cache = if crate::program() == crate::Program::Symaira {
        &SYMAIRA
    } else {
        &SYMDESK
    };
    cache.get_or_init(|| {
        let mut documents: Documents =
            serde_json::from_str(include_str!("../../../testdata/port/cli/cobra-help.json"))
                .expect("Go-generated Cobra documents");
        // The recording stays as it is; commands that came after the Go oracle
        // are inserted from the reviewed table (docs/rust-port/cli-additions.md).
        crate::cli_additions::apply(
            &mut documents.help,
            &mut documents.root_usage,
            crate::cli_additions::effective_for(crate::program() == crate::Program::Symaira),
        )
        .expect("declared CLI additions apply to the recorded documents");
        crate::cli_additions::apply_flags(
            &mut documents.help,
            crate::cli_additions::declared_flags(),
        )
        .expect("declared CLI flag additions apply to the recorded documents");
        if crate::program() == crate::Program::Symaira {
            // Only the displayed program name changes. Tool names, file paths
            // and recorded bytes stay frozen for the legacy binary.
            let name = crate::program().name();
            for text in documents
                .help
                .values_mut()
                .chain(documents.completion.values_mut())
            {
                *text = rebrand(text, name);
            }
            documents.root_usage = rebrand(&documents.root_usage, name);
        }
        documents
    })
}

/// `help <topics>` for a command declared in `assets/cli-additions.json`, or
/// `None` when the topics name no added command (Cobra's own answer applies).
pub fn added_help(topics: &[String]) -> Option<ExitCode> {
    let additions =
        crate::cli_additions::effective_for(crate::program() == crate::Program::Symaira);
    let (addition, consumed) = crate::cli_additions::find_help(additions, topics)?;
    match &addition.help {
        crate::cli_additions::Help::Text { text } => {
            let text = if crate::program() == crate::Program::Symaira {
                rebrand(text, crate::program().name())
            } else {
                text.clone()
            };
            (consumed == topics.len()).then(|| crate::write_stdout(text))
        }
        // The journal answers for itself: `help room note` is `room note --help`.
        crate::cli_additions::Help::Symroom => Some(symroom_cli::run(
            std::iter::once(OsString::from("symroom"))
                .chain(topics[consumed..].iter().map(OsString::from))
                .chain(std::iter::once(OsString::from("--help"))),
        )),
    }
}

pub fn render(path: &str) -> ExitCode {
    crate::write_stdout(documents().help[path].clone())
}

/// `completion <shell>` output; `key` is `bash` or `bash-no-descriptions`.
pub fn completion_script(key: &str) -> Option<&'static str> {
    documents().completion.get(key).map(String::as_str)
}

/// The root usage printed after `Unknown help topic`.
pub fn root_usage() -> &'static str {
    documents().root_usage.as_str()
}

/// Data that merely contains the old program name and must stay as recorded:
/// the per-vault state directory and the base-embed format name.
const KEEP: [&str; 2] = [".symdesk", "symdesk-base"];

/// Renames the displayed program in recorded help: the command name becomes
/// `name` and the prose product name becomes "Symaira". Literal paths and
/// format names in [`KEEP`] are left untouched.
pub(crate) fn rebrand(text: &str, name: &str) -> String {
    let mut out = text.to_owned();
    for (i, keep) in KEEP.iter().enumerate() {
        out = out.replace(keep, &format!("\u{0}{i}\u{0}"));
    }
    out = out.replace("SymDesk", "Symaira").replace("symdesk", name);
    for (i, keep) in KEEP.iter().enumerate() {
        out = out.replace(&format!("\u{0}{i}\u{0}"), keep);
    }
    out
}

#[cfg(test)]
mod rebrand_tests {
    use super::rebrand;

    #[test]
    fn renames_the_program_but_keeps_paths_and_format_names() {
        let text = "Usage:\n  symdesk serve\nRun the self-hosted SymDesk API\n\
                    history (.symdesk/history/) and <vault>/.symdesk/retention-rules.yaml\n\
                    Execute a symdesk-base embed specification\ncompdef _symdesk symdesk\n";
        assert_eq!(
            rebrand(text, "symaira"),
            "Usage:\n  symaira serve\nRun the self-hosted Symaira API\n\
             history (.symdesk/history/) and <vault>/.symdesk/retention-rules.yaml\n\
             Execute a symdesk-base embed specification\ncompdef _symaira symaira\n"
        );
    }
}
