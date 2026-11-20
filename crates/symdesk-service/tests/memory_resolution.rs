//! Desktop opens the memory database that `symbrain mcp` opens (plan P3, I-6).
//!
//! The gateway caches Brain's configuration once per process, so its answer is
//! taken in a fresh child process: this test binary re-runs its own
//! `child_resolution` test with the case's environment and working directory,
//! and the child writes two answers: Desktop's (`default_database`) and the
//! gateway's, computed as `symbrain-gateway` computes it (`SYMBRAIN_MEMORY_DB`,
//! else `symbrain_core::paths::resolve_memory_db_path`). The parent asserts that
//! they agree and that they equal the expected path.
#![cfg(all(unix, feature = "embedded-memory"))]

use std::{
    ffi::OsString,
    fs,
    path::{Path, PathBuf},
    process::Command,
    time::{SystemTime, UNIX_EPOCH},
};

const ANSWERS: &str = "SYMDESK_RESOLUTION_CHILD_OUT";

fn scratch(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-resolution-{name}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

/// Runs `child_resolution` in `cwd` with exactly `env` (plus `PATH`), and
/// returns `(desktop, gateway)`.
fn answers_in_child(root: &Path, cwd: &Path, env: &[(&str, OsString)]) -> (PathBuf, PathBuf) {
    let answers = root.join("answers.txt");
    let mut command = Command::new(std::env::current_exe().expect("test binary"));
    command
        .args([
            "child_resolution",
            "--exact",
            "--nocapture",
            "--test-threads=1",
        ])
        .env_clear()
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env(ANSWERS, &answers)
        .current_dir(cwd);
    for (name, value) in env {
        command.env(name, value);
    }
    let output = command.output().expect("spawn child");
    assert!(
        output.status.success(),
        "child failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let text = fs::read_to_string(&answers).expect("child answers");
    let mut lines = text.lines();
    (
        PathBuf::from(lines.next().expect("desktop answer")),
        PathBuf::from(lines.next().expect("gateway answer")),
    )
}

/// Asserts that Desktop and the gateway agree and open `expected`.
fn assert_agree(root: &Path, cwd: &Path, env: &[(&str, OsString)], expected: &Path) {
    let (desktop, gateway) = answers_in_child(root, cwd, env);
    assert_eq!(gateway, expected, "the gateway opens the expected database");
    assert_eq!(
        desktop, gateway,
        "Desktop opens the database the gateway opens"
    );
}

/// The child body. Does nothing unless the parent set [`ANSWERS`].
#[test]
fn child_resolution() {
    let Some(answers) = std::env::var_os(ANSWERS) else {
        return;
    };
    let desktop = symdesk_service::memory_store::default_database();
    // Mirrors `Gateway::with_memory_db`: `SYMBRAIN_MEMORY_DB` wins, then the
    // CLI's resolver (`memory_cli::resolve_db_path(None)`). A non-empty value is
    // required here; an empty `SYMBRAIN_MEMORY_DB` is treated as unset by Desktop.
    let gateway = std::env::var_os("SYMBRAIN_MEMORY_DB")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| symbrain_core::paths::resolve_memory_db_path(None));
    fs::write(
        answers,
        format!("{}\n{}\n", desktop.display(), gateway.display()),
    )
    .expect("write answers");
}

fn home_env(home: &Path) -> Vec<(&'static str, OsString)> {
    vec![("HOME", home.into())]
}

#[test]
fn without_configuration_both_open_the_data_directory_database() {
    let root = scratch("no-config");
    let home = root.join("home");
    let cwd = root.join("work");
    fs::create_dir_all(&cwd).expect("cwd");
    assert_agree(
        &root,
        &cwd,
        &home_env(&home),
        &home.join(".local/share/symbrain/memory/default.db"),
    );
}

#[test]
fn the_gateway_environment_variable_overrides_everything() {
    let root = scratch("env-gateway");
    let home = root.join("home");
    let cwd = root.join("work");
    fs::create_dir_all(&cwd).expect("cwd");
    let forced = root.join("gateway.db");
    let mut env = home_env(&home);
    env.push(("SYMBRAIN_MEMORY_DB", forced.clone().into()));
    env.push(("SYMBRAIN_MEMORY_DB_PATH", root.join("hook.db").into()));
    assert_agree(&root, &cwd, &env, &forced);
}

#[test]
fn the_path_hook_environment_variable_is_used_when_no_config_sets_a_path() {
    let root = scratch("env-hook");
    let home = root.join("home");
    let cwd = root.join("work");
    fs::create_dir_all(&cwd).expect("cwd");
    let hook = root.join("hook.db");
    let mut env = home_env(&home);
    env.push(("SYMBRAIN_MEMORY_DB_PATH", hook.clone().into()));
    assert_agree(&root, &cwd, &env, &hook);
}

#[test]
fn the_global_configuration_file_overrides_the_data_directory() {
    let root = scratch("config-file");
    let home = root.join("home");
    let cwd = root.join("work");
    fs::create_dir_all(&cwd).expect("cwd");
    let configured = root.join("configured.db");
    let config_dir = root.join("xdg-config").join("symmemory");
    fs::create_dir_all(&config_dir).expect("config dir");
    fs::write(
        config_dir.join("config.toml"),
        format!("[database]\npath = \"{}\"\n", configured.display()),
    )
    .expect("config file");
    let mut env = home_env(&home);
    env.push(("XDG_CONFIG_HOME", root.join("xdg-config").into()));
    assert_agree(&root, &cwd, &env, &configured);
}

#[test]
fn the_configuration_file_beats_the_path_hook_and_the_gateway_variable_beats_both() {
    let root = scratch("precedence");
    let home = root.join("home");
    let cwd = root.join("work");
    fs::create_dir_all(&cwd).expect("cwd");
    let configured = root.join("configured.db");
    let config_dir = root.join("xdg-config").join("symmemory");
    fs::create_dir_all(&config_dir).expect("config dir");
    fs::write(
        config_dir.join("config.toml"),
        format!("[database]\npath = \"{}\"\n", configured.display()),
    )
    .expect("config file");
    let mut env = home_env(&home);
    env.push(("XDG_CONFIG_HOME", root.join("xdg-config").into()));
    env.push(("SYMBRAIN_MEMORY_DB_PATH", root.join("hook.db").into()));
    assert_agree(&root, &cwd, &env, &configured);

    env.push(("SYMBRAIN_MEMORY_DB", root.join("gateway.db").into()));
    assert_agree(&root, &cwd, &env, &root.join("gateway.db"));
}

#[test]
fn a_project_configuration_file_in_the_working_directory_is_followed_by_both() {
    // The gateway reads `.symmemory.toml` from its working directory, so
    // Desktop does too: the database follows the directory the process runs in.
    let root = scratch("project-config");
    let home = root.join("home");
    let cwd = root.join("project");
    fs::create_dir_all(&cwd).expect("cwd");
    let project_db = root.join("project.db");
    fs::write(
        cwd.join(".symmemory.toml"),
        format!("[database]\npath = \"{}\"\n", project_db.display()),
    )
    .expect("project config");
    assert_agree(&root, &cwd, &home_env(&home), &project_db);
}
