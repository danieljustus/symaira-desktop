//! CLI byte checks for native `OpenCode` status and absent explicit user roots.

#[path = "../../test-support/coverage.rs"]
mod coverage;
#[path = "../../test-support/fs_walk.rs"]
mod fs_walk;

use std::process::{Command, Output};

use tempfile::TempDir;

mod skills_native_record;

fn expect(root: &TempDir, label: &str, command: &mut Command) -> Output {
    skills_native_record::expect(label, command, root.path())
}

fn command(root: &TempDir, args: &[&str]) -> Command {
    let home = root.path().join("home");
    let config = root.path().join("config");
    let data = root.path().join("data");
    let cache = root.path().join("cache");
    let project = root.path().join("project");
    for path in [&home, &config, &data, &cache, &project] {
        std::fs::create_dir_all(path).unwrap();
    }
    // `env_clear` also drops the temp-directory variables. Windows then falls
    // back to `%USERPROFILE%` (the fixture `home`) for the scratch directory
    // that `skills status` stages a fresh render in, which would change the
    // directory mtime that the read-only assertions compare. Point it at the
    // system temp directory, outside every fixture tree.
    let scratch = std::env::temp_dir();
    let mut command = Command::new(env!("CARGO_BIN_EXE_symbrain"));
    command
        .env_clear()
        .envs(coverage::profile_environment())
        .env("TMPDIR", &scratch)
        .env("TMP", &scratch)
        .env("TEMP", &scratch)
        .env("HOME", &home)
        .env("USERPROFILE", &home)
        .env("XDG_CONFIG_HOME", &config)
        .env("XDG_DATA_HOME", &data)
        .env("XDG_CACHE_HOME", &cache)
        .env("PATH", "/usr/bin:/bin")
        .env("LANG", "C.UTF-8")
        .env("LC_ALL", "C.UTF-8")
        .env("TZ", "UTC")
        .current_dir(project)
        .args(args);
    command
}

fn run(root: &TempDir, args: &[&str]) -> Output {
    command(root, args).output().unwrap()
}

#[test]
fn opencode_user_status_empty_table_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(output.stdout, b"No installed skills found.\n");
}

#[test]
fn opencode_user_status_populated_table_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let skill = root
        .path()
        .join("home")
        .join(".config")
        .join("opencode")
        .join("skills")
        .join("handwritten");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(skill.join("SKILL.md"), b"handwritten\n").unwrap();
    let output = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let expected = format!(
        "TARGET\tSKILL\tSTATUS\tMODE\tPATH\nopencode\thandwritten\tunmanaged\t-\t{}\n",
        skill.display()
    );
    assert_eq!(output.stdout, expected.as_bytes());
}

#[test]
fn opencode_user_status_empty_json_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(
        &root,
        &["skills", "status", "--target", "opencode", "--json"],
    );
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(
        output.stdout,
        b"{\"installs\":[],\"summary\":{\"in_sync\":0,\"stale\":0,\"harness_changed\":0,\"conflict\":0,\"orphaned\":0,\"unmanaged\":0}}\n"
    );
}

#[test]
fn default_user_status_empty_table_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "status"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(output.stdout, b"No installed skills found.\n");
}

#[test]
fn default_user_status_empty_json_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "status", "--json"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(
        output.stdout,
        b"{\"installs\":[],\"summary\":{\"in_sync\":0,\"stale\":0,\"harness_changed\":0,\"conflict\":0,\"orphaned\":0,\"unmanaged\":0}}\n"
    );
}

#[test]
fn empty_explicit_user_roots_are_native() {
    for target in ["claude", "codex", "hermes", "antigravity", "openclaw"] {
        let root = TempDir::new().unwrap();
        let output = run(&root, &["skills", "status", "--target", target]);
        assert!(
            output.status.success(),
            "{target} stderr: {:?}",
            output.stderr
        );
        assert!(
            output.stderr.is_empty(),
            "{target} stderr: {:?}",
            output.stderr
        );
        assert_eq!(output.stdout, b"No installed skills found.\n", "{target}");
    }
}

#[test]
fn configured_status_decodes_valid_config_and_keeps_go_for_the_rest() {
    // SKL-019: a valid config file is decoded natively (an absent library
    // lists no installs); a syntax error or an unscannable value stays on Go.
    let root = TempDir::new().unwrap();
    std::fs::create_dir_all(root.path().join("config/symskills")).unwrap();
    let config = root.path().join("config/symskills/config.toml");
    // A drive-less "/different/library" is relative on Windows, where Go
    // keeps such values on the fallback path; use a host-absolute directory.
    let library = root.path().join("different").join("library");
    let body = format!(
        "library_dir = \"{}\"\n",
        library.to_string_lossy().replace('\\', "/")
    );
    std::fs::write(&config, body).unwrap();
    let output = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stdout, b"No installed skills found.\n");
    for (body, what) in [
        (&b"library_dir = \n"[..], "syntax error"),
        (
            &b"library_dir = \"relative/library\"\n"[..],
            "relative library",
        ),
        (&b"cache_dir = \"/moved/cache\"\n"[..], "moved cache"),
    ] {
        std::fs::write(&config, body).unwrap();
        let mut status = command(&root, &["skills", "status", "--target", "opencode"]);
        expect(
            &root,
            &format!("status_opencode/configured/{what}"),
            &mut status,
        );
    }
}

#[test]
fn windows_path_in_a_basic_string_resets_the_config_natively_on_every_host() {
    // `"C:\Users\me"` is not valid TOML (`\U` needs eight hex digits), so Go's
    // `config.Load` fails and `loadSkillsEnv` falls back to the defaults. The
    // decision depends on the bytes, not the platform: no Go binary is needed.
    let root = TempDir::new().unwrap();
    std::fs::create_dir_all(root.path().join("config/symskills")).unwrap();
    let config = root.path().join("config/symskills/config.toml");
    std::fs::write(
        &config,
        b"library_dir = \"C:\\Users\\me\\library\"\nbase_dir = \"D:\\a\\_temp\\base\"\n",
    )
    .unwrap();
    let list = run(&root, &["skills", "list", "--json"]);
    assert!(list.status.success(), "list stderr: {:?}", list.stderr);
    assert_eq!(
        String::from_utf8_lossy(&list.stdout),
        "{\"skills\":[],\"category_counts\":{},\"issues\":[]}\n"
    );
    let status = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(
        status.status.success(),
        "status stderr: {:?}",
        status.stderr
    );
    assert_eq!(status.stdout, b"No installed skills found.\n");
    let doctor = run(&root, &["skills", "doctor", "--json"]);
    assert!(
        doctor.status.success(),
        "doctor stderr: {:?}",
        doctor.stderr
    );
    let report: serde_json::Value = serde_json::from_slice(&doctor.stdout).unwrap();
    let library = report["config"]["library_dir"].as_str().unwrap();
    assert!(
        std::path::Path::new(library).starts_with(root.path().join("data")),
        "default library expected, got {library}"
    );
    // A multi-line string keeps its Go-owned diagnostic.
    std::fs::write(&config, b"library_dir = \"\"\"C:\\Users\"\"\"\n").unwrap();
    let mut list = command(&root, &["skills", "list", "--json"]);
    expect(&root, "status_opencode/windows_path/multi-line", &mut list);
}

#[test]
fn default_status_with_dynamic_target_state_is_native() {
    let root = TempDir::new().unwrap();
    std::fs::create_dir_all(root.path().join("home/.config/opencode/skills")).unwrap();
    let mut status = command(&root, &["skills", "status"]);
    expect(&root, "status_opencode/default_dynamic_state", &mut status);
}

#[test]
fn legacy_go_config_wins_when_new_skills_config_dir_exists() {
    // Go reads `symskills/config.toml` whatever `symbrain/skills` holds; a
    // decoder hand-off in that file must reach Go.
    let root = TempDir::new().unwrap();
    std::fs::create_dir_all(root.path().join("config/symbrain/skills")).unwrap();
    std::fs::create_dir_all(root.path().join("config/symskills")).unwrap();
    std::fs::write(
        root.path().join("config/symskills/config.toml"),
        b"library_dir = \n",
    )
    .unwrap();
    let mut status = command(&root, &["skills", "status", "--target", "opencode"]);
    expect(&root, "status_opencode/legacy_config_wins", &mut status);
}

/// Writes a managed-marker install whose library source decides its row.
fn managed_marker_install(root: &TempDir) -> std::path::PathBuf {
    let skill = root.path().join("home/.config/opencode/skills/managed");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(skill.join("SKILL.md"), b"managed\n").unwrap();
    std::fs::write(
        skill.join(".symskills.json"),
        br#"{"schema_version":1,"managed_by":"symskills","target":"opencode","name":"managed","mode":"copy","installed":"2026-01-02T03:04:05Z","source_hash":"abc123","allow_executable":true}"#,
    )
    .unwrap();
    skill
}

fn status_of(output: &Output) -> String {
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let report: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(report["installs"][0].get("render_status").is_none());
    report["installs"][0]["status"].as_str().unwrap().to_owned()
}

fn tree_snapshot(root: &std::path::Path) -> Vec<(String, Vec<u8>)> {
    fn walk(path: &std::path::Path, root: &std::path::Path, out: &mut Vec<(String, Vec<u8>)>) {
        // Entries removed since the listing are gone, not an error.
        let Some(listing) = fs_walk::skip_vanished(std::fs::read_dir(path), path) else {
            return;
        };
        let mut entries: Vec<_> = listing
            .filter_map(|entry| fs_walk::skip_vanished(entry, path).map(|entry| entry.path()))
            .collect();
        entries.sort();
        for entry in entries {
            let rel = entry
                .strip_prefix(root)
                .unwrap()
                .to_string_lossy()
                .into_owned();
            let Some(metadata) = fs_walk::skip_vanished(std::fs::symlink_metadata(&entry), &entry)
            else {
                continue;
            };
            let stamp = metadata
                .modified()
                .unwrap()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            if metadata.is_dir() {
                out.push((format!("{rel}/ {stamp}"), Vec::new()));
                walk(&entry, root, out);
            } else {
                out.push((
                    format!("{rel} {stamp}"),
                    std::fs::read(&entry).unwrap_or_default(),
                ));
            }
        }
    }
    let mut out = Vec::new();
    walk(root, root, &mut out);
    out
}

#[test]
fn symskills_library_override_status_is_native_and_read_only() {
    let root = TempDir::new().unwrap();
    managed_marker_install(&root);
    let args = ["skills", "status", "--target", "opencode", "--json"];
    // Default library has no `managed` source: the install is orphaned.
    assert_eq!(status_of(&run(&root, &args)), "orphaned");

    // Unix temp aliases must not trigger the symlink fallback. Windows keeps
    // its plain spelling because canonicalization introduces a verbatim path.
    let alt = root.path().canonicalize().unwrap().join("alt");
    let library = alt.join("library");
    std::fs::create_dir_all(library.join("managed")).unwrap();
    std::fs::write(
        library.join("managed/SKILL.md"),
        b"---\nname: managed\ndescription: alt library\n---\n\nBody\n",
    )
    .unwrap();
    let before = tree_snapshot(root.path());
    let output = command(&root, &args)
        .env("SYMSKILLS_LIBRARY_DIR", &library)
        .output()
        .unwrap();
    // The override is honored (no longer orphaned) with no Go route at all.
    assert_eq!(status_of(&output), "stale");
    assert_eq!(
        tree_snapshot(root.path()),
        before,
        "status must be read-only"
    );

    // The same override pointing at an empty directory restores the orphan row.
    let empty = alt.join("empty");
    std::fs::create_dir_all(&empty).unwrap();
    let output = command(&root, &args)
        .env("SYMSKILLS_LIBRARY_DIR", &empty)
        .env("SYMSKILLS_BASE_DIR", alt.join("base"))
        .env("SYMSKILLS_VCS_ENABLED", "false")
        .env("SYMSKILLS_RENDER_DIR", alt.join("render"))
        .env("SYMSKILLS_PROFILES_DIR", alt.join("profiles"))
        .output()
        .unwrap();
    assert_eq!(status_of(&output), "orphaned");
}

#[test]
fn symskills_inert_overrides_do_not_add_the_render_extension() {
    let root = TempDir::new().unwrap();
    managed_marker_install(&root);
    // A retained render cache would add RENDER columns without any override.
    let cache = root
        .path()
        .join("data/symbrain/skills/rendered/opencode/managed");
    std::fs::create_dir_all(&cache).unwrap();
    std::fs::write(cache.join("SKILL.md"), b"managed\n").unwrap();
    let output = command(&root, &["skills", "status", "--target", "opencode"])
        .env("SYMSKILLS_VCS_ENABLED", "TRUE")
        .output()
        .unwrap();
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    let stdout = String::from_utf8(output.stdout).unwrap();
    assert!(
        stdout.starts_with("TARGET\tSKILL\tSTATUS\tMODE\tPATH\n"),
        "{stdout}"
    );
}

#[test]
fn symskills_cache_dir_override_is_native() {
    let root = TempDir::new().unwrap();
    let mut command = command(&root, &["skills", "status", "--target", "opencode"]);
    command.env("SYMSKILLS_CACHE_DIR", "/different/cache");
    expect(&root, "status_opencode/cache_dir", &mut command);
}

type Shape<'a> = (&'a [&'a str], &'a [(&'a str, &'a str)], &'a str);

#[test]
fn invalid_vcs_bool_resets_the_whole_config_natively() {
    // Go's `Load` fails on the bool and `loadSkillsEnv` swaps in the defaults,
    // the library override included: the report equals the plain default one.
    let root = TempDir::new().unwrap();
    let plain = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(plain.status.success(), "stderr: {:?}", plain.stderr);
    for value in ["maybe", ""] {
        let output = command(&root, &["skills", "status", "--target", "opencode"])
            .env("SYMSKILLS_VCS_ENABLED", value)
            .env("SYMSKILLS_LIBRARY_DIR", "/different/library")
            .output()
            .unwrap();
        assert!(output.status.success(), "{value:?}: {:?}", output.stderr);
        assert_eq!(output.stdout, plain.stdout, "{value:?}");
    }
}

#[test]
fn symskills_unreplayable_env_shapes_are_native() {
    let root = TempDir::new().unwrap();
    let file = root.path().join("not-a-dir");
    std::fs::write(&file, b"x").unwrap();
    let cases: &[Shape] = &[
        (
            &["skills", "status", "--target", "opencode"],
            &[("SYMSKILLS_LIBRARY_DIR", "relative/library")],
            "relative library",
        ),
        (
            &["skills", "status", "--target", "opencode"],
            &[("SYMSKILLS_BASE_DIR", "")],
            "empty base",
        ),
        (
            &["skills", "status", "--target", "opencode"],
            &[("SYMSKILLS_LIBRARY_DIR", file.to_str().unwrap())],
            "library is a file",
        ),
        (
            &["skills", "status", "--target", "claude"],
            &[("SYMSKILLS_LIBRARY_DIR", "/different/library")],
            "other target",
        ),
        (
            &["skills", "status"],
            &[("SYMSKILLS_LIBRARY_DIR", "/different/library")],
            "no target",
        ),
        (
            &["skills", "status", "--target", "opencode"],
            &[("SYMBRAIN_SKILLS_LIBRARY_DIR", "/different/library")],
            "native-only variable",
        ),
        (
            &[
                "skills", "status", "--target", "opencode", "--scope", "bogus",
            ],
            &[("SYMSKILLS_LIBRARY_DIR", "/different/library")],
            "unknown scope",
        ),
    ];
    for (args, env, what) in cases {
        let mut command = command(&root, args);
        for (key, value) in *env {
            command.env(key, value);
        }
        expect(
            &root,
            &format!("status_opencode/env_shape/{what}"),
            &mut command,
        );
    }
}

#[test]
fn symskills_library_override_symlink_is_native() {
    let root = TempDir::new().unwrap();
    let real = root.path().join("real-library");
    std::fs::create_dir_all(&real).unwrap();
    let link = root.path().join("linked-library");
    std::os::unix::fs::symlink(&real, &link).unwrap();
    let mut status = command(&root, &["skills", "status", "--target", "opencode"]);
    status.env("SYMSKILLS_LIBRARY_DIR", &link);
    expect(&root, "status_opencode/linked_library", &mut status);
}

#[test]
fn opencode_user_status_link_onto_file_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let skills = root.path().join("home/.config/opencode/skills");
    std::fs::create_dir_all(&skills).unwrap();
    let target = root.path().join("home/.config/opencode/plain.md");
    std::fs::write(&target, b"plain\n").unwrap();
    std::os::unix::fs::symlink(&target, skills.join("linkedfile")).unwrap();
    let output = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let expected = format!(
        "TARGET\tSKILL\tSTATUS\tMODE\tPATH\nopencode\tlinkedfile\tunmanaged\t-\t{}\n",
        skills.join("linkedfile").display()
    );
    assert_eq!(output.stdout, expected.as_bytes());
}

#[test]
fn opencode_user_status_symlink_chain_is_native() {
    let root = TempDir::new().unwrap();
    let skills = root.path().join("home/.config/opencode/skills");
    std::fs::create_dir_all(&skills).unwrap();
    let real = root.path().join("home/.config/opencode/real");
    std::fs::create_dir_all(&real).unwrap();
    std::fs::write(real.join("SKILL.md"), b"real\n").unwrap();
    let middle = root.path().join("home/.config/opencode/middle");
    std::os::unix::fs::symlink(&real, &middle).unwrap();
    std::os::unix::fs::symlink(&middle, skills.join("chain")).unwrap();
    let mut status = command(&root, &["skills", "status", "--target", "opencode"]);
    expect(&root, "status_opencode/user_symlink_chain", &mut status);
}

#[test]
fn opencode_user_status_marker_states_are_native() {
    // Go reports these markers with encoding/json error text and keeps the
    // fields it managed to fill (an unknown schema_version is even accepted
    // outright), so the native scan leaves them to Go instead of exchanging
    // one set of bytes for another.
    let markers: [(&str, &[u8]); 4] = [
        ("broken", b"{not json"),
        ("emptymarker", b""),
        (
            "wrongtype",
            br#"{"schema_version":1,"managed_by":"symskills","target":"opencode","name":"wrongtype","mode":"copy","installed":5,"source_hash":"abc123"}"#,
        ),
        (
            "schema",
            br#"{"schema_version":99,"managed_by":"symskills","target":"opencode","name":"schema","mode":"copy","installed":"2026-01-02T03:04:05Z","source_hash":"abc123"}"#,
        ),
    ];
    for (name, marker) in markers {
        let root = TempDir::new().unwrap();
        let skill = root
            .path()
            .join(format!("home/.config/opencode/skills/{name}"));
        std::fs::create_dir_all(&skill).unwrap();
        std::fs::write(skill.join("SKILL.md"), b"body\n").unwrap();
        std::fs::write(skill.join(".symskills.json"), marker).unwrap();
        let mut status = command(&root, &["skills", "status", "--target", "opencode"]);
        expect(
            &root,
            &format!("status_opencode/marker/{name}"),
            &mut status,
        );
    }
}

#[test]
fn opencode_user_status_managed_marker_row_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let skill = root
        .path()
        .join("home")
        .join(".config")
        .join("opencode")
        .join("skills")
        .join("managed");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(skill.join("SKILL.md"), b"managed\n").unwrap();
    std::fs::write(
        skill.join(".symskills.json"),
        br#"{"schema_version":1,"managed_by":"symskills","target":"opencode","name":"managed","mode":"copy","installed":"2026-01-02T03:04:05Z","source_hash":"abc123","allow_executable":true}"#,
    )
    .unwrap();
    let output = run(
        &root,
        &["skills", "status", "--target", "opencode", "--json"],
    );
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let path = serde_json::to_string(&skill.to_string_lossy()).unwrap();
    let expected = format!(
        "{{\"installs\":[{{\"target\":\"opencode\",\"name\":\"managed\",\"path\":{path},\"status\":\"orphaned\",\"mode\":\"copy\",\"installed_at\":\"2026-01-02T03:04:05Z\",\"source_hash\":\"abc123\",\"allow_executable\":true}}],\"summary\":{{\"in_sync\":0,\"stale\":0,\"harness_changed\":0,\"conflict\":0,\"orphaned\":1,\"unmanaged\":0}}}}\n"
    );
    assert_eq!(output.stdout, expected.as_bytes());
}

#[test]
fn opencode_project_status_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    // Project scope resolves its root from the process working directory, and
    // Go's `os.Getwd` with no inherited `PWD` (which `env_clear` guarantees)
    // returns the symlink-resolved path -- measured: `/private/var/...`, not
    // the `/var/...` spelling `TempDir` hands out on macOS. The shipped bytes
    // therefore carry the resolved root, so the expectation has to be built
    // from it too. Only this case needs it: every other case in this file is
    // user scope, where the root comes from the environment verbatim.
    let resolved = root.path().canonicalize().unwrap();
    let skill = resolved
        .join("project")
        .join(".opencode")
        .join("skills")
        .join("handwritten");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(skill.join("SKILL.md"), b"handwritten\n").unwrap();
    let output = run(
        &root,
        &[
            "skills", "status", "--target", "opencode", "--scope", "project",
        ],
    );
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let expected = format!(
        "TARGET\tSKILL\tSTATUS\tMODE\tPATH\nopencode\thandwritten\tunmanaged\t-\t{}\n",
        skill.display()
    );
    assert_eq!(output.stdout, expected.as_bytes());
}

#[test]
fn opencode_project_status_ignores_the_user_root() {
    let root = TempDir::new().unwrap();
    let user_skill = root.path().join("home/.config/opencode/skills/user-only");
    std::fs::create_dir_all(&user_skill).unwrap();
    std::fs::write(user_skill.join("SKILL.md"), b"user\n").unwrap();
    let project_skill = root.path().join("project/.opencode/skills/only-here");
    std::fs::create_dir_all(&project_skill).unwrap();
    std::fs::write(project_skill.join("SKILL.md"), b"project\n").unwrap();
    let output = run(
        &root,
        &[
            "skills", "status", "--target", "opencode", "--scope", "project",
        ],
    );
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert!(!String::from_utf8_lossy(&output.stdout).contains("user-only"));
    assert!(String::from_utf8_lossy(&output.stdout).contains("only-here"));
}

#[test]
fn opencode_project_status_symlink_chain_is_native() {
    let root = TempDir::new().unwrap();
    let skills = root.path().join("project/.opencode/skills");
    std::fs::create_dir_all(&skills).unwrap();
    let real = root.path().join("project/.opencode/real");
    std::fs::create_dir_all(&real).unwrap();
    std::fs::write(real.join("SKILL.md"), b"real\n").unwrap();
    let middle = root.path().join("project/.opencode/middle");
    std::os::unix::fs::symlink(&real, &middle).unwrap();
    std::os::unix::fs::symlink(&middle, skills.join("chain")).unwrap();
    let mut status = command(
        &root,
        &[
            "skills", "status", "--target", "opencode", "--scope", "project",
        ],
    );
    expect(&root, "status_opencode/project_symlink_chain", &mut status);
}

#[test]
fn opencode_project_status_no_scope_flag_defaults_to_user() {
    let root = TempDir::new().unwrap();
    let project_skill = root.path().join("project/.opencode/skills/only-here");
    std::fs::create_dir_all(&project_skill).unwrap();
    std::fs::write(project_skill.join("SKILL.md"), b"project\n").unwrap();
    let output = run(&root, &["skills", "status", "--target", "opencode"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stdout, b"No installed skills found.\n");
}

#[test]
fn opencode_user_status_json_escapes_html_like_go() {
    let root = TempDir::new().unwrap();
    let skill = root
        .path()
        .join("home")
        .join(".config")
        .join("opencode")
        .join("skills")
        .join("a&b");
    std::fs::create_dir_all(&skill).unwrap();
    std::fs::write(skill.join("SKILL.md"), b"esc\n").unwrap();
    let output = run(
        &root,
        &["skills", "status", "--target", "opencode", "--json"],
    );
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    // Go encodes with `json.Encoder`, which escapes `&`, `<` and `>`.
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("a\\u0026b"), "{stdout}");
    assert!(!stdout.contains("a&b"), "{stdout}");
}
