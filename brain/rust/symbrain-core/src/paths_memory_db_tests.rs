//! `resolve_memory_db_path`: override > config > env hook > data directory.

use std::ffi::{OsStr, OsString};
use std::path::PathBuf;

use crate::paths::resolve_memory_db_path_with;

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
