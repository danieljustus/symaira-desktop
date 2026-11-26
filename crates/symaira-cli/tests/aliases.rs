//! N2a acceptance: hidden aliases print one stderr line, never on stdout.
#![deny(unsafe_code)]

mod support;
use support::{alias, brain_profile, command, initialize, notice, run, scratch, unified};

use std::{io::Write, process::Stdio};

#[cfg(unix)]
#[test]
fn each_alias_emits_exactly_one_deprecation_line_on_stderr() {
    let root = scratch("aliases");
    for (name, args, replacement) in [
        (
            "symdesk",
            vec!["--version"],
            "\"symaira\" (see symaira help)",
        ),
        ("symbrain", vec!["version"], "\"symaira agents\""),
        ("symroom", vec!["version"], "\"symaira room\""),
    ] {
        let binary = alias(&root, name);
        let args: Vec<&str> = args.iter().copied().collect();
        let output = run(&root, &binary, &args);
        assert_eq!(
            output.stderr,
            notice(name, replacement).as_bytes(),
            "{name} stderr"
        );
        assert!(
            !output.stdout.is_empty(),
            "{name} must still answer on stdout"
        );
        assert!(
            !String::from_utf8_lossy(&output.stdout).contains("deprecated"),
            "{name} stdout"
        );
        assert!(output.status.success(), "{name} exit: {:?}", output.status);
    }
}

#[cfg(unix)]
#[test]
fn mcp_stdout_is_pure_json_rpc_under_aliases_and_agents() {
    let root = scratch("mcp");
    let profile = brain_profile(&root).to_string_lossy().into_owned();
    let desk_alias = alias(&root, "symdesk");
    let brain_alias = alias(&root, "symbrain");

    for (label, binary, args, expected_name, expected_stderr) in [
        (
            "symaira mcp",
            unified(),
            vec!["mcp"],
            "symaira",
            String::new(),
        ),
        (
            "symaira agents mcp",
            unified(),
            vec!["agents", "mcp", "--profile-file", &profile],
            "symbrain",
            String::new(),
        ),
        (
            "symdesk mcp alias",
            desk_alias,
            vec!["mcp"],
            "symdesk",
            notice("symdesk", "\"symaira\" (see symaira help)"),
        ),
        (
            "symbrain mcp alias",
            brain_alias,
            vec!["mcp", "--profile-file", &profile],
            "symbrain",
            notice("symbrain", "\"symaira agents\""),
        ),
    ] {
        let mut child = command(&root, &binary, &args)
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(initialize().as_bytes())
            .unwrap();
        let output = child.wait_with_output().unwrap();
        let stdout = String::from_utf8(output.stdout).unwrap();
        assert!(!stdout.contains("deprecated"), "{label}: notice on stdout");
        let response: serde_json::Value = serde_json::from_str(stdout.trim()).unwrap_or_else(|e| {
            panic!("{label}: stdout is not one JSON-RPC response: {e}\n{stdout:?}")
        });
        assert_eq!(
            response["result"]["serverInfo"]["name"], expected_name,
            "{label}"
        );
        assert_eq!(output.stderr, expected_stderr.as_bytes(), "{label} stderr");
        assert!(output.status.success(), "{label} exit: {:?}", output.status);
    }
}
