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
            for text in documents.help.values_mut() {
                *text = text.replace("symdesk", name);
            }
            documents.root_usage = documents.root_usage.replace("symdesk", name);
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
            (consumed == topics.len()).then(|| crate::write_stdout(text.clone()))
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
