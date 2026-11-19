//! `resolve_memory_db_path`: override > config > env hook > data directory.

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

use crate::memory_config::{database_of, snapshot, snapshot_database};
use crate::paths::{
    resolve_memory_db_path_from, resolve_memory_db_path_uncached_in, resolve_memory_db_path_with,
};

fn resolve(
    override_path: Option<&str>,
    configured: &str,
    env: Option<&str>,
    xdg: Option<&std::path::Path>,
    home: Option<&std::path::Path>,
) -> PathBuf {
    resolve_memory_db_path_with(
        override_path.map(OsStr::new),
        OsStr::new(configured),
        env.map(OsString::from),
        xdg,
        home,
    )
}

#[test]
fn precedence_is_override_then_config_then_env_then_data_directory() {
    let home = tempfile::tempdir().expect("home");
    let default = home.path().join(".local/share/symbrain/memory/default.db");
    let home = Some(home.path());
    assert_eq!(
        resolve(Some("/flag.db"), "/cfg.db", Some("/env.db"), None, home),
        PathBuf::from("/flag.db")
    );
    assert_eq!(
        resolve(Some(""), "/cfg.db", Some("/env.db"), None, home),
        PathBuf::from("/cfg.db")
    );
    assert_eq!(
        resolve(None, "/cfg.db", Some("/env.db"), None, home),
        PathBuf::from("/cfg.db")
    );
    assert_eq!(
        resolve(None, "", Some("/env.db"), None, home),
        PathBuf::from("/env.db")
    );
    assert_eq!(resolve(None, "", None, None, home), default);
}

#[test]
fn without_xdg_or_home_the_database_is_dot_memory() {
    assert_eq!(
        resolve(None, "", None, None, None),
        PathBuf::from(".memory/default.db")
    );
    // A relative XDG root is ignored.
    assert_eq!(
        resolve(None, "", None, Some(std::path::Path::new("relative")), None),
        PathBuf::from(".memory/default.db")
    );
}

#[test]
fn absolute_xdg_data_home_wins_over_home() {
    let xdg = tempfile::tempdir().expect("xdg");
    let home = tempfile::tempdir().expect("home");
    assert_eq!(
        resolve(None, "", None, Some(xdg.path()), Some(home.path())),
        xdg.path().join("symbrain/memory/default.db")
    );
}

#[test]
fn legacy_symmemory_store_is_used_when_it_holds_the_data() {
    // (current dir, current db, legacy dir, legacy db) -> legacy chosen
    let cases = [
        ((false, false, false, false), false),
        ((true, false, false, false), false),
        ((false, false, true, false), true),
        ((false, false, true, true), true),
        ((true, true, true, true), false),
        ((true, false, true, false), false),
        // #1017: an empty current dir must not shadow legacy data.
        ((true, false, true, true), true),
    ];
    for ((cur_dir, cur_db, leg_dir, leg_db), want_legacy) in cases {
        let home = tempfile::tempdir().expect("tempdir");
        let base = home.path().join(".local/share");
        let current = base.join("symbrain/memory");
        let legacy = base.join("symmemory");
        for (dir, db, path) in [(cur_dir, cur_db, &current), (leg_dir, leg_db, &legacy)] {
            if dir {
                std::fs::create_dir_all(path).expect("dir");
            }
            if db {
                std::fs::write(path.join("default.db"), b"").expect("db");
            }
        }
        let got = resolve(None, "", None, None, Some(home.path()));
        let want = if want_legacy { &legacy } else { &current };
        assert_eq!(
            got,
            want.join("default.db"),
            "case {cur_dir} {cur_db} {leg_dir} {leg_db}"
        );
    }
}

/// Environment lookup over a fixed table; unset names are `None`.
type EnvLookup = Box<dyn Fn(&str) -> Option<OsString>>;

fn env_of(table: &[(&str, OsString)]) -> EnvLookup {
    let table: Vec<(String, OsString)> = table
        .iter()
        .map(|(name, value)| ((*name).to_owned(), value.clone()))
        .collect();
    Box::new(move |name| {
        table
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.clone())
    })
}

#[test]
fn environment_wiring_reads_the_test_hook_xdg_and_a_non_empty_home() {
    let home = tempfile::tempdir().expect("home");
    let xdg = tempfile::tempdir().expect("xdg");
    let home_value = home.path().as_os_str().to_owned();
    let configured = OsStr::new("");

    // The env test hook sits below the configured path and above the data dir.
    let env = env_of(&[
        ("SYMBRAIN_MEMORY_DB_PATH", OsString::from("/hook.db")),
        ("HOME", home_value.clone()),
    ]);
    assert_eq!(
        resolve_memory_db_path_from(None, configured, &env),
        PathBuf::from("/hook.db")
    );
    assert_eq!(
        resolve_memory_db_path_from(None, OsStr::new("/cfg.db"), &env),
        PathBuf::from("/cfg.db")
    );
    assert_eq!(
        resolve_memory_db_path_from(Some(OsStr::new("/flag.db")), OsStr::new("/cfg.db"), &env),
        PathBuf::from("/flag.db")
    );

    // An absolute XDG_DATA_HOME wins over HOME; a relative one is ignored.
    let env = env_of(&[
        ("XDG_DATA_HOME", xdg.path().as_os_str().to_owned()),
        ("HOME", home_value.clone()),
    ]);
    assert_eq!(
        resolve_memory_db_path_from(None, configured, &env),
        xdg.path().join("symbrain/memory/default.db")
    );
    let env = env_of(&[
        ("XDG_DATA_HOME", OsString::from("relative")),
        ("HOME", home_value),
    ]);
    assert_eq!(
        resolve_memory_db_path_from(None, configured, &env),
        home.path().join(".local/share/symbrain/memory/default.db")
    );

    // An empty HOME counts as unset.
    let env = env_of(&[("HOME", OsString::new())]);
    assert_eq!(
        resolve_memory_db_path_from(None, configured, &env),
        PathBuf::from(".memory/default.db")
    );
}

#[test]
fn the_process_snapshot_is_loaded_once_and_shared() {
    let first = snapshot();
    let second = snapshot();
    assert_eq!(
        first.map(<[_]>::as_ptr),
        second.map(<[_]>::as_ptr),
        "one snapshot per process"
    );
    assert_eq!(
        snapshot_database(),
        database_of(first.unwrap_or_default()),
        "the database view is derived from the same snapshot"
    );
}

#[test]
fn the_uncached_resolver_sees_config_changes_between_calls() {
    let home = tempfile::tempdir().expect("home");
    let project = tempfile::tempdir().expect("project");
    let global = home.path().join(".config/symmemory/config.toml");
    std::fs::create_dir_all(global.parent().expect("parent")).expect("dir");
    let env = |extra: Vec<(&'static str, OsString)>| {
        let mut table = vec![("HOME", home.path().as_os_str().to_owned())];
        table.extend(extra);
        env_of(&table)
    };
    let resolve = |env: &dyn Fn(&str) -> Option<OsString>| {
        resolve_memory_db_path_uncached_in(None, Some(project.path()), env)
    };

    std::fs::write(&global, "[database]\npath = \"/first.db\"\n").expect("config");
    assert_eq!(resolve(&env(vec![])), PathBuf::from("/first.db"));

    std::fs::write(&global, "[database]\npath = \"/second.db\"\n").expect("config");
    assert_eq!(
        resolve(&env(vec![])),
        PathBuf::from("/second.db"),
        "a changed global config is picked up without a restart"
    );

    std::fs::write(
        project.path().join(".symmemory.toml"),
        "[database]\npath = \"/project.db\"\n",
    )
    .expect("project config");
    assert_eq!(resolve(&env(vec![])), PathBuf::from("/project.db"));

    let with_env = env(vec![("SYMMEMORY_DATABASE_PATH", OsString::from("/env.db"))]);
    assert_eq!(resolve(&with_env), PathBuf::from("/env.db"));

    // The documented Go parity: an invalid unrelated known field discards the
    // whole config, including the database override.
    std::fs::write(
        &global,
        "[database]\npath = \"/second.db\"\n[conflict]\nmax_candidates = \"many\"\n",
    )
    .expect("invalid config");
    std::fs::remove_file(project.path().join(".symmemory.toml")).expect("remove project");
    assert_eq!(
        resolve(&env(vec![])),
        home.path().join(".local/share/symbrain/memory/default.db")
    );

    std::fs::remove_file(&global).expect("remove");
    assert_eq!(
        resolve(&env(vec![])),
        home.path().join(".local/share/symbrain/memory/default.db"),
        "no config at all falls through to the data directory"
    );
}
