//! Loader precedence and the "any invalid field discards everything" rule.

use std::ffi::OsString;
use std::os::unix::ffi::OsStringExt;

use super::{Entry, Setting, database_of, go_string, load_in};

struct Sandbox {
    home: tempfile::TempDir,
    project: tempfile::TempDir,
}

impl Sandbox {
    fn new() -> Self {
        Self {
            home: tempfile::tempdir().expect("home"),
            project: tempfile::tempdir().expect("project"),
        }
    }

    fn global(&self, toml: &str) {
        let dir = self.home.path().join(".config/symmemory");
        std::fs::create_dir_all(&dir).expect("dir");
        std::fs::write(dir.join("config.toml"), toml).expect("global config");
    }

    fn project(&self, toml: &str) {
        std::fs::write(self.project.path().join(".symmemory.toml"), toml).expect("project config");
    }

    fn load(&self, env: &[(&str, OsString)]) -> Option<Vec<Entry>> {
        let home = self.home.path().as_os_str().to_owned();
        let env: Vec<(String, OsString)> = env
            .iter()
            .map(|(name, value)| ((*name).to_owned(), value.clone()))
            .collect();
        load_in(Some(self.project.path()), move |name| {
            if name == "HOME" {
                return Some(home.clone());
            }
            env.iter()
                .find(|(key, _)| key == name)
                .map(|(_, value)| value.clone())
        })
    }
}

fn database(entries: Option<&Vec<Entry>>) -> OsString {
    database_of(entries.map_or(&[], Vec::as_slice))
}

#[test]
fn empty_sources_apply_nothing() {
    let sandbox = Sandbox::new();
    assert_eq!(sandbox.load(&[]), Some(Vec::new()));
    assert!(database(sandbox.load(&[]).as_ref()).is_empty());
}

#[test]
fn project_overrides_global_and_environment_overrides_both() {
    let sandbox = Sandbox::new();
    sandbox.global("[database]\npath = \"/global.db\"\n");
    assert_eq!(database(sandbox.load(&[]).as_ref()), "/global.db");
    sandbox.project("[database]\npath = \"/project.db\"\n");
    assert_eq!(database(sandbox.load(&[]).as_ref()), "/project.db");
    let loaded = sandbox.load(&[("SYMMEMORY_DATABASE_PATH", OsString::from("/env.db"))]);
    assert_eq!(database(loaded.as_ref()), "/env.db");
}

#[test]
fn environment_database_keeps_non_utf8_bytes() {
    let sandbox = Sandbox::new();
    let raw = OsString::from_vec(b"/tmp/\xffmemory.db".to_vec());
    let loaded = sandbox.load(&[("SYMMEMORY_DATABASE_PATH", raw.clone())]);
    assert_eq!(database(loaded.as_ref()), raw);
}

#[test]
fn an_invalid_known_field_discards_the_database_override_too() {
    let sandbox = Sandbox::new();
    sandbox.global("[database]\npath = \"/global.db\"\n[server]\nhttp_port = \"not a number\"\n");
    assert_eq!(sandbox.load(&[]), None);
    let invalid_env = [("SYMMEMORY_SERVER_HTTP_PORT", OsString::from("x"))];
    assert_eq!(sandbox.load(&invalid_env), None);
}

#[test]
fn unreadable_toml_and_missing_home_discard_the_config() {
    let sandbox = Sandbox::new();
    sandbox.global("this is = not [valid");
    assert_eq!(sandbox.load(&[]), None);
    assert_eq!(load_in(None, |_| None), None);
}

#[test]
fn unknown_keys_are_ignored_and_typed_values_become_text() {
    let sandbox = Sandbox::new();
    sandbox.global(
        "[mystery]\nkey = 1\n[security]\nrequire_profile = true\ntrusted_proxies = [\"10.0.0.1\", \"::1\"]\n[conflict]\nnear_dup_threshold = 0.9\nmax_candidates = 7\n",
    );
    let entries = sandbox.load(&[]).expect("loads");
    let find = |path: &str| {
        entries
            .iter()
            .find(|entry| entry.path == path)
            .map(|entry| entry.setting.clone())
    };
    assert_eq!(
        find("security.require_profile"),
        Some(Setting::Scalar("true".into()))
    );
    assert_eq!(
        find("security.trusted_proxies"),
        Some(Setting::List(vec!["10.0.0.1".into(), "::1".into()]))
    );
    assert_eq!(
        find("conflict.near_dup_threshold"),
        Some(Setting::Scalar("0.9".into()))
    );
    assert_eq!(
        find("conflict.max_candidates"),
        Some(Setting::Scalar("7".into()))
    );
    assert_eq!(entries.len(), 4);
}

#[test]
fn go_string_replaces_every_invalid_byte() {
    assert_eq!(go_string(b"ok"), "ok");
    assert_eq!(go_string(b"a\xffb"), "a\u{fffd}b");
    assert_eq!(go_string(b"\xe2\x82"), "\u{fffd}\u{fffd}");
}
