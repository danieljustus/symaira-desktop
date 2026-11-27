//! N2a acceptance: root help is the recorded usage, renamed, plus `agents`.
#![deny(unsafe_code)]

mod support;

#[path = "../../symdesk-cli/src/cli_additions.rs"]
#[allow(dead_code)]
mod cli_additions;

use support::{run, scratch, unified};

const AGENTS_SHORT: &str = "Agent context and tools: profiles, skills, memory, harnesses, guard and the MCP gateway (formerly symbrain)";

/// Mirror of `symdesk_cli::help_cli::rebrand`: program name renamed, the
/// per-vault `.symdesk` directory and the `symdesk-base` format kept.
fn rebrand(text: &str) -> String {
    text.replace(".symdesk", "\u{0}d")
        .replace("symdesk-base", "\u{0}b")
        .replace("SymDesk", "Symaira")
        .replace("symdesk", "symaira")
        .replace("\u{0}b", "symdesk-base")
        .replace("\u{0}d", ".symdesk")
}

#[test]
fn root_help_is_recorded_usage_with_program_name_and_agents_group() {
    let root = scratch("help");
    let frozen: serde_json::Value =
        serde_json::from_str(include_str!("../../../testdata/port/cli/cobra-help.json")).unwrap();
    let mut help: std::collections::BTreeMap<String, String> =
        serde_json::from_value(frozen["help"].clone()).unwrap();
    let mut usage = frozen["help"][""].as_str().unwrap().to_owned();
    cli_additions::apply(&mut help, &mut usage, cli_additions::declared()).unwrap();
    let expected = rebrand(&usage).replace(
        "Additional Commands:\n",
        &format!(
            "Agent Commands:\n  {:<11} {AGENTS_SHORT}\n\nAdditional Commands:\n",
            "agents"
        ),
    );

    for args in [vec!["--help"], vec!["help"]] {
        let output = run(&root, &unified(), &args);
        assert!(output.status.success(), "{args:?}: {:?}", output.status);
        assert!(output.stderr.is_empty(), "{args:?} stderr");
        assert_eq!(
            String::from_utf8(output.stdout).unwrap(),
            expected,
            "{args:?} stdout"
        );
    }

    let topic = run(&root, &unified(), &["help", "agents"]);
    assert!(topic.status.success());
    let text = String::from_utf8(topic.stdout).unwrap();
    assert!(text.contains(AGENTS_SHORT), "{text}");
    assert!(text.contains("agents"), "{text}");
    assert!(topic.stderr.is_empty());

    let serve = run(&root, &unified(), &["help", "serve"]);
    let text = String::from_utf8(serve.stdout).unwrap();
    assert!(text.contains("Symaira API"), "{text}");
    assert!(!text.contains("SymDesk"), "{text}");

    // Help for commands newer than the recording and completion scripts are
    // renamed as well.
    for args in [
        vec!["help", "memory"],
        vec!["help", "meeting", "available"],
        vec!["completion", "bash"],
        vec!["completion", "zsh"],
    ] {
        let output = run(&root, &unified(), &args);
        assert!(output.status.success(), "{args:?}: {:?}", output.status);
        let text = String::from_utf8(output.stdout).unwrap();
        assert!(!text.contains("symdesk"), "{args:?}: {text}");
        assert!(!text.contains("SymDesk"), "{args:?}: {text}");
    }
    let bash = String::from_utf8(run(&root, &unified(), &["completion", "bash"]).stdout).unwrap();
    assert!(bash.contains("__start_symaira symaira"), "{bash}");
}

#[test]
fn a_new_group_is_opt_in_and_missing_headings_are_still_rejected() {
    let frozen: serde_json::Value =
        serde_json::from_str(include_str!("../../../testdata/port/cli/cobra-help.json")).unwrap();
    let doc = frozen["root_usage"].as_str().unwrap();
    let mut addition = cli_additions::Addition {
        parent: String::new(),
        name: "agents".to_owned(),
        group: "Agent Commands".to_owned(),
        short: AGENTS_SHORT.to_owned(),
        help: cli_additions::Help::Text {
            text: format!("{AGENTS_SHORT}\n"),
        },
        new_group: true,
    };
    let inserted = cli_additions::augment("", doc, &[addition.clone()]).unwrap();
    assert!(inserted.contains(&format!(
        "Agent Commands:\n  {:<11} {AGENTS_SHORT}\n\nAdditional Commands:\n",
        "agents"
    )));
    addition.new_group = false;
    assert!(cli_additions::augment("", doc, &[addition]).is_err());
}
