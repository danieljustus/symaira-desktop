//! `symbrain mcp` with the core `desk` alias: the bundled `symdesk mcp` worker is
//! started exactly when the profile enables `desk`; `--allow-write` is passed only
//! for write-class allowlists; `servers.desk.vault` selects the vault; the
//! `vault_health` collision is resolved as `desk_vault_health`; `desk_related`
//! follows the memory setting; a legacy foreign `desk` warns on stderr.
//!
//! The workers are fake scripts that log their argv and speak minimal MCP, so the
//! tests check what the real gateway binary spawns, not what Desktop does.

#[path = "../../test-support/coverage.rs"]
mod coverage;
#[path = "../../test-support/spawn_retrying_busy.rs"]
mod spawn_retrying_busy;

use std::fmt::Write as _;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::time::{Duration, Instant};

use serde_json::Value;
use tempfile::TempDir;

/// `{tools}`, `{log}` and `{name}` are substituted per fake worker.
const FAKE_WORKER: &str = r#"#!/usr/bin/python3
import json
import sys
import time

with open("{log}", "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\n")

TOOLS = json.loads('''{tools}''')

for line in sys.stdin:
    try:
        request = json.loads(line)
    except Exception:
        continue
    if "id" not in request:
        continue
    method = request.get("method")
    if method == "initialize":
        result = {"protocolVersion": "2024-11-05", "capabilities": {"tools": {}}, "serverInfo": {"name": "{name}", "version": "1"}}
    elif method == "tools/list":
        result = {"tools": TOOLS}
    elif method == "tools/call":
        tool = request["params"]["name"]
        if request["params"].get("arguments", {}).get("sleep"):
            time.sleep(6)
        result = {"content": [{"type": "text", "text": "called " + tool + " by {name}"}], "isError": False}
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32601, "message": "Method not found"}}), flush=True)
        continue
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
"#;

/// Child catalog as the real worker lists it with `--allow-write`: a read tool,
/// the read `vault_health`, and a write tool (child names).
const DESK_TOOLS_JSON: &str = r#"[
  {"name": "desk_status", "description": "fake", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
  {"name": "desk_search", "description": "fake", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
  {"name": "desk_related", "description": "fake", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
  {"name": "vault_health", "description": "fake", "inputSchema": {"type": "object"}, "annotations": {"readOnlyHint": true}},
  {"name": "desk_ingest", "description": "fake", "inputSchema": {"type": "object"}}
]"#;

const VAULT_TOOLS_JSON: &str = r#"[
  {"name": "health", "description": "credential vault health", "inputSchema": {"type": "object"}},
  {"name": "get_entry", "description": "fake", "inputSchema": {"type": "object"}}
]"#;

struct Setup {
    root: TempDir,
}

impl Setup {
    fn new() -> Self {
        let root = TempDir::new().unwrap();
        for dir in ["bin", "home", "managed/.symaira/bin", "vault"] {
            std::fs::create_dir_all(root.path().join(dir)).unwrap();
        }
        Self { root }
    }

    fn path(&self, relative: &str) -> PathBuf {
        self.root.path().join(relative)
    }

    /// Writes a fake executable `binary` into `dir`, logging argv to `log_name`.
    fn install_in(
        &self,
        dir: &Path,
        binary: &str,
        name: &str,
        tools: &str,
        log_name: &str,
    ) -> PathBuf {
        let log = self.path(log_name);
        let script = FAKE_WORKER
            .replace("{log}", &log.to_string_lossy())
            .replace("{tools}", tools)
            .replace("{name}", name);
        let path = dir.join(binary);
        std::fs::write(&path, script).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn install_desk_on_path(&self) {
        self.install_in(
            &self.path("bin"),
            "symdesk",
            "symdesk",
            DESK_TOOLS_JSON,
            "symdesk-path.log",
        );
    }

    fn install_vault_on_path(&self) {
        self.install_in(
            &self.path("bin"),
            "symvault",
            "symvault",
            VAULT_TOOLS_JSON,
            "symvault.log",
        );
    }

    /// argv of every invocation of a fake worker log, in order.
    fn invocations(&self, log_name: &str) -> Vec<Vec<String>> {
        match std::fs::read_to_string(self.path(log_name)) {
            Ok(text) => text
                .lines()
                .map(|line| serde_json::from_str(line).unwrap())
                .collect(),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(error) => panic!("read {log_name}: {error}"),
        }
    }

    fn write_profile(&self, name: &str, text: &str) -> PathBuf {
        let path = self.path(&format!("{name}.toml"));
        std::fs::write(&path, text).unwrap();
        path
    }

    /// The real gateway, from a private copy: workers are looked up beside the
    /// gateway binary first, and in the joined workspace `target/debug` also
    /// holds the real `symdesk`, which would shadow the fake on `PATH`.
    fn gateway(&self) -> PathBuf {
        let dir = self.path("gateway");
        let binary = dir.join("symbrain");
        if !binary.exists() {
            std::fs::create_dir_all(&dir).unwrap();
            std::fs::copy(env!("CARGO_BIN_EXE_symbrain"), &binary).unwrap();
        }
        binary
    }

    /// Runs the real gateway: `initialize`, `tools/list`, `tools/call` `desk_status`, EOF.
    fn run(&self, profile: &Path, path_env: &str) -> Output {
        self.run_call(&self.gateway(), profile, path_env, "{}")
    }

    /// Like [`Setup::run`], with the gateway `binary` and the `desk_status`
    /// call's `arguments` (a JSON object) given explicitly.
    fn run_call(&self, binary: &Path, profile: &Path, path_env: &str, arguments: &str) -> Output {
        let root = self.root.path();
        let mut command = Command::new(binary);
        command
            .env_clear()
            .envs(coverage::profile_environment())
            .args(["mcp", "--profile-file", &profile.to_string_lossy()])
            .env("HOME", root.join("managed"))
            .env("XDG_CONFIG_HOME", root.join("config"))
            .env("XDG_DATA_HOME", root.join("home/.local/share"))
            .env("XDG_CACHE_HOME", root.join("cache"))
            .env("XDG_STATE_HOME", root.join("state"))
            .env("PATH", path_env)
            .env("TMPDIR", root)
            .current_dir(root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        let mut child = spawn_retrying_busy::spawn(&mut command);
        let call = format!(
            r#"{{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{{"name":"desk_status","arguments":{arguments}}}}}"#
        );
        let input = format!(
            "{}\n{}\n{call}\n",
            r#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#,
            r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        );
        child
            .stdin
            .as_mut()
            .unwrap()
            .write_all(input.as_bytes())
            .unwrap();
        drop(child.stdin.take());
        child.wait_with_output().unwrap()
    }

    fn run_default(&self, profile: &Path) -> Output {
        self.run(profile, &self.path("bin").to_string_lossy())
    }
}

fn responses(output: &Output) -> Vec<Value> {
    String::from_utf8(output.stdout.clone())
        .expect("stdout is UTF-8")
        .lines()
        .map(|line| serde_json::from_str(line).expect("stdout is pure JSON-RPC"))
        .collect()
}

fn tool_names(output: &Output) -> Vec<String> {
    let all = responses(output);
    assert!(all.len() >= 2, "{all:?}");
    all[1]["result"]["tools"]
        .as_array()
        .expect("tools array")
        .iter()
        .map(|tool| tool["name"].as_str().unwrap().to_string())
        .collect()
}

fn call_reply(output: &Output) -> String {
    let all = responses(output);
    all.get(2).map_or_default(ToString::to_string)
}

fn assert_clean_stderr(output: &Output) {
    assert!(
        output.stderr.is_empty(),
        "unexpected stderr: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

fn read_only_desk_profile(extra: &str) -> String {
    let mut text = String::from("[profile]\nname = \"desk\"\n\n[servers.desk]\nenabled = true\n");
    let _ = write!(
        text,
        "tools_allow = [\"desk_status\", \"desk_search\"]\n{extra}"
    );
    text
}

#[test]
fn read_only_allowlist_starts_symdesk_mcp_without_allow_write() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile("read", &read_only_desk_profile(""));
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    let names = tool_names(&output);
    assert!(names.contains(&"desk_status".to_string()), "{names:?}");
    assert!(names.contains(&"desk_search".to_string()), "{names:?}");
    assert!(
        !names.contains(&"desk_ingest".to_string()),
        "write tool leaked: {names:?}"
    );
    assert!(
        !names.contains(&"desk_related".to_string()),
        "memory is off: {names:?}"
    );
    assert!(
        call_reply(&output).contains("called desk_status by symdesk"),
        "{}",
        call_reply(&output)
    );
    assert_eq!(setup.invocations("symdesk-path.log"), [["mcp"]]);
}

#[test]
fn write_allowlist_passes_allow_write_to_the_worker() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "write",
        "[profile]\nname = \"write\"\n\n[servers.desk]\nenabled = true\ntools_allow = [\"desk_status\", \"desk_ingest\"]\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    assert!(tool_names(&output).contains(&"desk_ingest".to_string()));
    assert_eq!(
        setup.invocations("symdesk-path.log"),
        [["mcp", "--allow-write"]]
    );
}

#[test]
fn enabled_desk_without_allowlist_starts_the_worker_and_exposes_nothing() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "bare",
        "[profile]\nname = \"bare\"\n\n[servers.desk]\nenabled = true\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    let names = tool_names(&output);
    for leaked in [
        "desk_status",
        "desk_search",
        "desk_ingest",
        "desk_related",
        "vault_health",
    ] {
        assert!(
            !names.contains(&leaked.to_string()),
            "default-deny broken: {names:?}"
        );
    }
    assert_eq!(setup.invocations("symdesk-path.log"), [["mcp"]]);
}

#[test]
fn desk_not_enabled_never_starts_symdesk() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile("plain", "[profile]\nname = \"plain\"\n");
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    assert_eq!(
        setup.invocations("symdesk-path.log"),
        [] as [std::vec::Vec<std::string::String>; 0]
    );
}

#[test]
fn servers_desk_vault_selects_the_vault_before_the_subcommand() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let vault = setup.path("vault");
    let profile = setup.write_profile(
        "vaulted",
        &format!(
            "[profile]\nname = \"vaulted\"\n\n[servers.desk]\nenabled = true\nvault = \"{}\"\ntools_allow = [\"desk_status\"]\n",
            vault.to_string_lossy()
        ),
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    assert_eq!(
        setup.invocations("symdesk-path.log"),
        [vec![
            "--vault".to_string(),
            vault.to_string_lossy().into_owned(),
            "mcp".to_string(),
        ]]
    );
}

#[test]
fn vault_and_desk_enabled_together_start_and_keep_both_health_tools() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    setup.install_vault_on_path();
    let profile = setup.write_profile(
        "both",
        "[profile]\nname = \"both\"\n\n[servers.vault]\nenabled = true\nmode = \"full\"\n\n[servers.desk]\nenabled = true\ntools_allow = [\"desk_vault_health\", \"desk_status\"]\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    let names = tool_names(&output);
    assert!(
        names.contains(&"vault_health".to_string()),
        "credential health: {names:?}"
    );
    assert!(
        names.contains(&"desk_vault_health".to_string()),
        "desk health: {names:?}"
    );
    assert!(names.contains(&"desk_status".to_string()), "{names:?}");
    assert_eq!(
        names
            .iter()
            .filter(|name| name.as_str() == "vault_health")
            .count(),
        1,
        "{names:?}"
    );
}

#[test]
fn desk_related_is_hidden_without_memory_and_listed_with_it() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let without = setup.write_profile(
        "no-memory",
        "[profile]\nname = \"no-memory\"\n\n[servers.desk]\nenabled = true\ntools_allow = [\"desk_related\"]\n",
    );
    let output = setup.run_default(&without);
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(!tool_names(&output).contains(&"desk_related".to_string()));

    let with = setup.write_profile(
        "with-memory",
        "[profile]\nname = \"with-memory\"\n\n[servers.memory]\nenabled = true\nmode = \"read_only\"\n\n[servers.desk]\nenabled = true\ntools_allow = [\"desk_related\"]\n",
    );
    let output = setup.run_default(&with);
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(tool_names(&output).contains(&"desk_related".to_string()));
}

#[test]
fn legacy_foreign_desk_warns_once_and_follows_the_core_alias() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "legacy",
        "[profile]\nname = \"legacy\"\n\n[servers.desk]\nenabled = true\ncommand = \"symdesk\"\nargs = [\"mcp\"]\naccess = \"read\"\ntools_allow = [\"desk_status\"]\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    let warnings: Vec<&str> = stderr
        .lines()
        .filter(|line| line.contains(r#"a foreign server named "desk""#))
        .collect();
    assert_eq!(warnings.len(), 1, "{stderr}");
    assert!(warnings[0].starts_with("symbrain mcp: "), "{stderr}");
    assert!(tool_names(&output).contains(&"desk_status".to_string()));
    assert_eq!(setup.invocations("symdesk-path.log"), [["mcp"]]);
}

#[test]
fn a_managed_copy_is_used_only_when_no_path_copy_exists() {
    let setup = Setup::new();
    let managed = setup.install_in(
        &setup.path("managed/.symaira/bin"),
        "symdesk",
        "symdesk-managed",
        DESK_TOOLS_JSON,
        "symdesk-managed.log",
    );
    assert!(managed.is_file());
    let profile = setup.write_profile("managed-only", &read_only_desk_profile(""));
    let output = setup.run(&profile, "/usr/bin:/bin");

    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(
        call_reply(&output).contains("by symdesk-managed"),
        "{}",
        call_reply(&output)
    );
    assert_eq!(setup.invocations("symdesk-managed.log"), [["mcp"]]);

    setup.install_desk_on_path();
    let output = setup.run_default(&profile);
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(
        call_reply(&output).contains("by symdesk\""),
        "a PATH copy must beat the managed copy: {}",
        call_reply(&output)
    );
}

#[test]
fn symdesk_is_looked_up_beside_symbrain_then_path_then_managed() {
    let setup = Setup::new();
    let exe_dir = setup.path("sibling");
    std::fs::create_dir_all(&exe_dir).unwrap();
    let binary = exe_dir.join("symbrain");
    std::fs::copy(env!("CARGO_BIN_EXE_symbrain"), &binary).unwrap();
    setup.install_in(
        &exe_dir,
        "symdesk",
        "symdesk-sibling",
        DESK_TOOLS_JSON,
        "symdesk-sibling.log",
    );
    setup.install_desk_on_path();
    setup.install_in(
        &setup.path("managed/.symaira/bin"),
        "symdesk",
        "symdesk-managed",
        DESK_TOOLS_JSON,
        "symdesk-managed.log",
    );
    let profile = setup.write_profile("order", &read_only_desk_profile(""));
    let path_env = setup.path("bin").to_string_lossy().into_owned();

    let output = setup.run_call(&binary, &profile, &path_env, "{}");
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(
        call_reply(&output).contains("by symdesk-sibling"),
        "the copy beside symbrain wins: {}",
        call_reply(&output)
    );
    assert_eq!(setup.invocations("symdesk-sibling.log"), [["mcp"]]);

    std::fs::remove_file(exe_dir.join("symdesk")).unwrap();
    let output = setup.run_call(&binary, &profile, &path_env, "{}");
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(
        call_reply(&output).contains("by symdesk\""),
        "PATH beats the managed copy: {}",
        call_reply(&output)
    );

    std::fs::remove_file(setup.path("bin/symdesk")).unwrap();
    let output = setup.run_call(&binary, &profile, &path_env, "{}");
    assert!(output.status.success(), "{:?}", output.stderr);
    assert!(
        call_reply(&output).contains("by symdesk-managed"),
        "managed is the last resort: {}",
        call_reply(&output)
    );
}

#[test]
fn call_timeout_from_the_profile_reaches_the_worker_broker() {
    // The worker sleeps 6 s on a call that carries `sleep`; the profile allows
    // 1 s. The call must fail in about 1 s, not wait for the worker (the
    // broker default is 30 s and the desk default 120 s).
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "timeout",
        "[profile]\nname = \"timeout\"\n\n[servers.desk]\nenabled = true\ncall_timeout = 1\ntools_allow = [\"desk_status\"]\n",
    );
    let path_env = setup.path("bin").to_string_lossy().into_owned();
    // A fast call through the same gateway and worker measures the process
    // start-up, which a loaded CI host stretches to several seconds; only the
    // time beyond it belongs to the call.
    let started = Instant::now();
    let control = setup.run_call(&setup.gateway(), &profile, &path_env, "{}");
    let baseline = started.elapsed();
    assert!(
        call_reply(&control).contains("called desk_status"),
        "the control call reaches the worker: {}",
        call_reply(&control)
    );
    let started = Instant::now();
    let output = setup.run_call(&setup.gateway(), &profile, &path_env, r#"{"sleep":true}"#);
    let elapsed = started.elapsed();

    assert!(output.status.success(), "{:?}", output.stderr);
    // The broker reports a timed-out call as a tool error (`isError: true`).
    // Without the profile's 1 s the worker would answer after 6 s, well inside
    // the broker's 30 s default, so this reply alone shows the timeout applied.
    let reply = call_reply(&output);
    assert!(
        reply.contains("broker: tools/call: timeout") && !reply.contains("called desk_status"),
        "the slow call must fail as a timeout: {reply}"
    );
    assert!(
        elapsed < baseline + Duration::from_secs(5),
        "a 1 s call_timeout took {elapsed:?} against a 6 s worker (start-up {baseline:?})"
    );
}

#[test]
fn allowlist_entries_outside_the_desk_universe_warn_once_each_and_do_not_fail() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "unknown",
        "[profile]\nname = \"unknown\"\n\n[servers.desk]\nenabled = true\ntools_allow = [\"desk_status\", \"vault_health\", \"vault_health\", \"mystery_tool\"]\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    for name in ["vault_health", "mystery_tool"] {
        let warnings = stderr
            .lines()
            .filter(|line| line.contains(&format!("tools_allow entry \"{name}\"")))
            .count();
        assert_eq!(warnings, 1, "{name} warned {warnings} times: {stderr}");
    }
    let names = tool_names(&output);
    assert!(names.contains(&"desk_status".to_string()), "{names:?}");
    for ignored in ["vault_health", "mystery_tool"] {
        assert!(
            !names.contains(&ignored.to_string()),
            "{ignored} must not be exposed: {names:?}"
        );
    }
    assert_eq!(setup.invocations("symdesk-path.log"), [["mcp"]]);
}

#[test]
fn servers_desk_vault_expands_a_leading_tilde_to_the_home_directory() {
    let setup = Setup::new();
    setup.install_desk_on_path();
    let profile = setup.write_profile(
        "tilde",
        "[profile]\nname = \"tilde\"\n\n[servers.desk]\nenabled = true\nvault = \"~/vault\"\ntools_allow = [\"desk_status\"]\n",
    );
    let output = setup.run_default(&profile);

    assert!(output.status.success(), "{:?}", output.stderr);
    assert_clean_stderr(&output);
    // HOME is the `managed` directory in this harness.
    assert_eq!(
        setup.invocations("symdesk-path.log"),
        [vec![
            "--vault".to_string(),
            setup.path("managed/vault").to_string_lossy().into_owned(),
            "mcp".to_string(),
        ]]
    );
}
