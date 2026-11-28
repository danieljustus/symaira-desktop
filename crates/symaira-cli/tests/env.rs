//! N2b acceptance: new environment names win, old names fall back once.
#![deny(unsafe_code)]

mod support;

use std::io::Write;
use std::process::Stdio;

use support::{alias, command, initialize, scratch, unified};

fn doctor_vault(
    root: &std::path::Path,
    binary: &std::path::Path,
    extra: &[(&str, &str)],
) -> serde_json::Value {
    let mut cmd = command(root, binary, &["doctor", "--json"]);
    for (name, value) in extra {
        cmd.env(name, value);
    }
    let output = cmd.output().unwrap();
    // `doctor` may exit non-zero for unrelated workspace findings; the JSON
    // report itself is the contract under test here.
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn new_name_wins_and_old_name_is_a_fallback() {
    let root = scratch("env-desk");
    let old = root.join("old-vault").to_string_lossy().into_owned();
    let new = root.join("new-vault").to_string_lossy().into_owned();
    std::fs::create_dir_all(&old).unwrap();
    std::fs::create_dir_all(&new).unwrap();
    let both = doctor_vault(
        &root,
        &unified(),
        &[("SYMDESK_VAULT", &old), ("SYMAIRA_VAULT", &new)],
    );
    assert_eq!(both["vault"]["path"].as_str(), Some(new.as_str()));

    let fallback = doctor_vault(&root, &unified(), &[("SYMDESK_VAULT", &old)]);
    assert_eq!(fallback["vault"]["path"].as_str(), Some(old.as_str()));
}

#[cfg(unix)]
#[test]
fn deprecation_notice_is_one_stderr_line_and_never_on_mcp_stdout() {
    let root = scratch("env-notice");
    let profile = support::brain_profile(&root).to_string_lossy().into_owned();
    let old = root.join("old-vault").to_string_lossy().into_owned();

    for (label, binary, args, allowed_extra_line) in [
        ("symaira mcp", unified(), vec!["mcp"], None),
        (
            "symaira agents mcp",
            unified(),
            vec!["agents", "mcp", "--profile-file", &profile],
            None,
        ),
        (
            "symdesk alias mcp",
            alias(&root, "symdesk"),
            vec!["mcp"],
            Some(support::notice("symdesk", "\"symaira\" (see symaira help)")),
        ),
    ] {
        let mut child = command(&root, &binary, &args)
            .env("SYMDESK_VAULT", &old)
            .env("SYMBRAIN_DEFAULT_PROFILE", "legacy")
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
        let stderr = String::from_utf8(output.stderr).unwrap();
        let response: serde_json::Value = serde_json::from_str(stdout.trim())
            .unwrap_or_else(|error| panic!("{label}: bad stdout: {error}\n{stdout:?}"));
        assert!(
            response["result"]["serverInfo"]["name"].is_string(),
            "{label}"
        );
        assert!(!stdout.contains("deprecated"), "{label}");
        let lines: Vec<&str> = stderr.lines().collect();
        let is_alias = binary.file_name().is_some_and(|name| name != "symaira");
        let deprecations: Vec<&str> = lines
            .iter()
            .copied()
            .filter(|line| line.contains("deprecated") && line.contains("environment variable"))
            .collect();
        // An alias call prints exactly one line (the alias notice); the env
        // notice is emitted only for a direct `symaira` invocation.
        assert_eq!(
            deprecations.len(),
            usize::from(!is_alias),
            "{label}: {stderr:?}"
        );
        if !is_alias {
            assert!(
                deprecations[0].contains("SYMDESK_VAULT")
                    && deprecations[0].contains("SYMBRAIN_DEFAULT_PROFILE"),
                "{label}: {stderr:?}"
            );
        }
        assert_eq!(lines.len(), 1, "{label}: {stderr:?}");
        if let Some(extra) = allowed_extra_line {
            assert_eq!(lines[0], extra.trim_end(), "{label}: {stderr:?}");
        }
    }
}
