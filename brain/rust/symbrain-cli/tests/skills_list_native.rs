//! CLI byte checks for the native `skills list` empty-library slice.

#[path = "../../test-support/coverage.rs"]
mod coverage;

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
    let mut command = Command::new(env!("CARGO_BIN_EXE_symbrain"));
    command
        .env_clear()
        .envs(coverage::profile_environment())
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
fn empty_library_table_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "list"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(output.stdout, b"No skills in the library.\n");
}

#[test]
fn empty_library_json_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "list", "--json"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    // Go renders this with `json.Encoder`: compact, no trailing spaces.
    assert_eq!(
        output.stdout,
        b"{\"skills\":[],\"category_counts\":{},\"issues\":[]}\n"
    );
}

fn write_library_skill(root: &TempDir, name: &str, extra: &str) -> std::path::PathBuf {
    let directory = root
        .path()
        .join("data")
        .join("symbrain")
        .join("skills")
        .join("library")
        .join(name);
    std::fs::create_dir_all(&directory).unwrap();
    std::fs::write(
        directory.join("SKILL.md"),
        format!("---\nname: {name}\ndescription: {name} skill\nlicense: Apache-2.0\n{extra}---\n\n# {name}\n"),
    )
    .unwrap();
    directory
}

fn list_json(root: &TempDir) -> serde_json::Value {
    let output = run(root, &["skills", "list", "--json"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    serde_json::from_slice(&output.stdout).unwrap()
}

#[test]
fn populated_library_is_reported_natively() {
    let root = TempDir::new().unwrap();
    let skill = write_library_skill(&root, "demo", "");
    let value = list_json(&root);
    let entry = &value["skills"][0];
    assert_eq!(entry["name"], "demo");
    assert_eq!(entry["description"], "demo skill");
    assert_eq!(entry["path"], skill.display().to_string());
    // Go's record fields: filesystem times, always an array, a null last_used.
    assert!(entry["created_at"].as_str().unwrap().ends_with('Z'));
    assert!(entry["modified_at"].as_str().unwrap().ends_with('Z'));
    assert_eq!(entry["installs"].as_array().unwrap().len(), 0);
    assert!(entry["last_used"].is_null());
    assert_eq!(
        value["issues"].as_array().unwrap().as_slice(),
        [] as [serde_json::Value; 0]
    );
}

#[test]
fn category_variants_collapse_to_one_spelling() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "alpha", "category: \"Guides\"\n");
    write_library_skill(&root, "beta", "category: \"  guides  \"\n");
    write_library_skill(&root, "gamma", "category: \"GUIDES\"\n");
    let value = list_json(&root);
    assert_eq!(value["category_counts"]["Guides"], 3);
    for entry in value["skills"].as_array().unwrap() {
        assert_eq!(entry["category"], "Guides");
    }
}

#[test]
fn marker_install_and_access_time_fill_the_record() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "demo", "");
    let installed = root.path().join("home/.config/opencode/skills/demo");
    std::fs::create_dir_all(&installed).unwrap();
    std::fs::write(installed.join("SKILL.md"), b"# demo\n").unwrap();
    std::fs::write(
        installed.join(".symskills.json"),
        br#"{"schema_version":1,"managed_by":"symskills","target":"opencode","name":"demo","mode":"copy","installed":"2026-01-02T03:04:05Z","source_hash":"abc123"}"#,
    )
    .unwrap();
    {
        use std::time::{Duration, SystemTime};
        let written = SystemTime::UNIX_EPOCH + Duration::from_secs(1_767_323_045);
        let accessed = written + Duration::from_secs(3600);
        std::fs::File::open(installed.join("SKILL.md")).unwrap();
        let times = std::fs::FileTimes::new()
            .set_accessed(accessed)
            .set_modified(written);
        std::fs::File::options()
            .write(true)
            .open(installed.join("SKILL.md"))
            .unwrap()
            .set_times(times)
            .unwrap();
    }
    let value = list_json(&root);
    let entry = &value["skills"][0];
    let installs = entry["installs"].as_array().unwrap();
    assert_eq!(installs.len(), 1);
    assert_eq!(installs[0]["target"], "opencode");
    assert_eq!(installs[0]["installed_at"], "2026-01-02T03:04:05Z");
    {
        // atime > mtime and beyond the install gap: the only usage evidence.
        assert_eq!(entry["last_used"], "2026-01-02T04:04:05Z");
        assert_eq!(entry["last_used_source"], "install_atime");
    }
}

#[test]
fn access_time_inside_the_install_gap_is_not_usage() {
    // A read within a minute of the install is symskills' own bookkeeping, not
    // harness usage; Go reports no evidence there and so does this path.
    use std::time::{Duration, SystemTime};

    let root = TempDir::new().unwrap();
    write_library_skill(&root, "demo", "");
    let installed = root.path().join("home/.config/opencode/skills/demo");
    std::fs::create_dir_all(&installed).unwrap();
    std::fs::write(installed.join("SKILL.md"), b"# demo\n").unwrap();
    std::fs::write(
        installed.join(".symskills.json"),
        br#"{"schema_version":1,"managed_by":"symskills","target":"opencode","name":"demo","mode":"copy","installed":"2026-01-02T03:04:05Z","source_hash":"abc123"}"#,
    )
    .unwrap();
    let written = SystemTime::UNIX_EPOCH + Duration::from_secs(1_767_323_045);
    let times = std::fs::FileTimes::new()
        .set_accessed(written + Duration::from_secs(30))
        .set_modified(written);
    std::fs::File::options()
        .write(true)
        .open(installed.join("SKILL.md"))
        .unwrap()
        .set_times(times)
        .unwrap();

    let value = list_json(&root);
    let entry = &value["skills"][0];
    assert_eq!(entry["installs"].as_array().unwrap().len(), 1);
    assert!(
        entry["last_used"].is_null(),
        "last_used: {}",
        entry["last_used"]
    );
    assert!(entry["last_used_source"].is_null());
}

#[test]
fn unloadable_library_entry_is_native() {
    // Go reports these with cap-std error text that the native path does not
    // reproduce, so the whole report stays on Go.
    for (name, body) in [
        ("broken", "no frontmatter here\n"),
        ("empty-dir", ""),
        ("exceeds maximum", ""),
        ("must be a regular file", ""),
        ("escapes skill root", ""),
    ] {
        let root = TempDir::new().unwrap();
        write_library_skill(&root, "good", "");
        let directory = root.path().join("data/symbrain/skills/library").join(name);
        std::fs::create_dir_all(&directory).unwrap();
        if !body.is_empty() {
            std::fs::write(directory.join("SKILL.md"), body).unwrap();
        }
        let mut list = command(&root, &["skills", "list", "--json"]);
        expect(&root, &format!("list/unloadable_entry/{name}"), &mut list);
    }
}

#[test]
fn empty_library_with_extra_flag_is_native() {
    let root = TempDir::new().unwrap();
    let mut list = command(&root, &["skills", "list", "--bogus"]);
    expect(&root, "list/bogus_flag", &mut list);
}

#[test]
fn sync_dry_run_json_matches_go_bytes() {
    let root = TempDir::new().unwrap();
    let output = run(&root, &["skills", "sync", "--dry-run", "--json"]);
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    assert_eq!(output.stdout, b"{\"results\":[],\"dry_run\":true}\n");
}

#[test]
fn oversize_skill_md_is_reported_natively_as_skill_load_even_with_an_override() {
    for override_dir in [false, true] {
        let root = TempDir::new().unwrap();
        let skill = write_library_skill(&root, "large", "");
        std::fs::File::create(skill.join("SKILL.md"))
            .unwrap()
            .set_len(symbrain_skills::MAX_INPUT_SIZE + 1)
            .unwrap();
        let mut process = command(&root, &["skills", "list", "--json"]);
        if override_dir {
            process.env("SYMBRAIN_SKILLS_LIBRARY_DIR", skill.parent().unwrap());
        }
        let output = process.output().unwrap();
        assert!(output.status.success(), "{:?}", output.stderr);
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(value["issues"][0]["code"], "skill_load");
        assert_eq!(output.stderr, [] as [u8; 0]);
    }
}

#[test]
fn special_installed_marker_does_not_block_or_fabricate_an_install() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "demo", "");
    let destination = root.path().join("home/.config/opencode/skills/demo");
    std::fs::create_dir_all(&destination).unwrap();
    assert!(
        Command::new("mkfifo")
            .arg(destination.join(".symskills.json"))
            .status()
            .unwrap()
            .success()
    );
    let (sender, receiver) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        sender.send(list_json(&root)).unwrap();
    });
    let value = receiver
        .recv_timeout(std::time::Duration::from_secs(2))
        .expect("metadata must not wait for a FIFO writer");
    assert_eq!(
        value["skills"][0]["installs"]
            .as_array()
            .unwrap()
            .as_slice(),
        [] as [serde_json::Value; 0]
    );
}

#[test]
fn symskills_library_override_moves_the_scan_natively() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "default-library-skill", "");
    // Unix temp aliases (macOS `/var`) are symlinked ancestors the override
    // gate keeps on Go, so pin the real path. Windows keeps the plain
    // `C:\...` spelling a user types: `canonicalize` there yields a verbatim
    // `\\?\C:\...` path that the gate deliberately leaves to Go.
    let alternate = root.path().canonicalize().unwrap().join("alt-library");
    std::fs::create_dir_all(alternate.join("moved")).unwrap();
    std::fs::write(
        alternate.join("moved/SKILL.md"),
        "---\nname: moved\ndescription: moved skill\nlicense: Apache-2.0\n---\n\n# moved\n",
    )
    .unwrap();
    let output = command(&root, &["skills", "list", "--json"])
        .env("SYMSKILLS_LIBRARY_DIR", &alternate)
        .output()
        .unwrap();
    assert!(output.status.success(), "stderr: {:?}", output.stderr);
    assert_eq!(output.stderr, [] as [u8; 0]);
    let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
    let skills = value["skills"].as_array().unwrap();
    assert_eq!(skills.len(), 1);
    assert_eq!(skills[0]["name"], "moved");
    assert_eq!(
        skills[0]["path"],
        alternate.join("moved").display().to_string()
    );
}

#[test]
fn inert_symskills_overrides_do_not_change_the_report() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "demo", "");
    let plain = run(&root, &["skills", "list", "--json"]);
    assert!(plain.status.success());
    let mut command = command(&root, &["skills", "list", "--json"]);
    let configured = command
        .env("SYMSKILLS_BASE_DIR", "/different/base")
        .env("SYMSKILLS_RENDER_DIR", "/different/render")
        .env("SYMSKILLS_CACHE_DIR", "/different/cache")
        .env("SYMSKILLS_PROFILES_DIR", "/different/profiles")
        .env("SYMSKILLS_VCS_ENABLED", "false")
        .output()
        .unwrap();
    assert!(
        configured.status.success(),
        "stderr: {:?}",
        configured.stderr
    );
    assert_eq!(configured.stdout, plain.stdout);
    assert_eq!(configured.stderr, [] as [u8; 0]);
}

#[test]
fn config_file_library_is_listed_natively_with_go_precedence() {
    // SKL-019: `library_dir` of a valid config file moves the scan, the
    // project file overrides the global one, the environment overrides both,
    // and an apply error or an invalid VCS bool resets to the default library.
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "default-skill", "");
    let base = root.path().canonicalize().unwrap();
    let make_library = |name: &str| {
        let dir = base.join(name);
        std::fs::create_dir_all(dir.join(name)).unwrap();
        std::fs::write(
            dir.join(name).join("SKILL.md"),
            format!("---\nname: {name}\ndescription: {name} skill\nlicense: Apache-2.0\n---\n\n# {name}\n"),
        )
        .unwrap();
        dir
    };
    let (global, project, from_env) = (
        make_library("global"),
        make_library("project"),
        make_library("fromenv"),
    );
    let names = |output: Output| -> Vec<String> {
        assert!(output.status.success(), "stderr: {:?}", output.stderr);
        let value: serde_json::Value = serde_json::from_slice(&output.stdout).unwrap();
        value["skills"]
            .as_array()
            .unwrap()
            .iter()
            .map(|skill| skill["name"].as_str().unwrap().to_owned())
            .collect()
    };
    std::fs::create_dir_all(root.path().join("config/symskills")).unwrap();
    let config = root.path().join("config/symskills/config.toml");
    let project_config = root.path().join("project/.symskills.toml");
    let toml_path = |dir: &std::path::Path| dir.display().to_string().replace('\\', "/");
    std::fs::write(
        &config,
        format!("library_dir = \"{}\"\n", toml_path(&global)),
    )
    .unwrap();
    assert_eq!(names(run(&root, &["skills", "list", "--json"])), ["global"]);

    std::fs::write(
        &project_config,
        format!("library_dir = \"{}\"\n", toml_path(&project)),
    )
    .unwrap();
    assert_eq!(
        names(run(&root, &["skills", "list", "--json"])),
        ["project"]
    );

    let overridden = command(&root, &["skills", "list", "--json"])
        .env("SYMSKILLS_LIBRARY_DIR", &from_env)
        .output()
        .unwrap();
    assert_eq!(names(overridden), ["fromenv"]);

    // Wrong type: Go resets everything, the environment included.
    std::fs::write(&config, "cache_dir = 5\n").unwrap();
    let reset = command(&root, &["skills", "list", "--json"])
        .env("SYMSKILLS_LIBRARY_DIR", &from_env)
        .output()
        .unwrap();
    assert_eq!(names(reset), ["default-skill"]);
    std::fs::remove_file(&config).unwrap();
    std::fs::remove_file(&project_config).unwrap();
    let invalid_bool = command(&root, &["skills", "list", "--json"])
        .env("SYMSKILLS_LIBRARY_DIR", &from_env)
        .env("SYMSKILLS_VCS_ENABLED", "maybe")
        .output()
        .unwrap();
    assert_eq!(names(invalid_bool), ["default-skill"]);
}

#[test]
fn config_file_native_only_env_and_bad_overrides_are_native() {
    let root = TempDir::new().unwrap();
    write_library_skill(&root, "demo", "");
    std::fs::create_dir_all(root.path().join("config/symskills")).unwrap();
    // Syntax errors are the decoder's hand-off to Go (which owns the message).
    std::fs::write(
        root.path().join("config/symskills/config.toml"),
        "library_dir = \n",
    )
    .unwrap();
    let mut list = command(&root, &["skills", "list", "--json"]);
    expect(&root, "list/config_syntax_error", &mut list);
    std::fs::write(
        root.path().join("config/symskills/config.toml"),
        "library_dir = \"relative/library\"\n",
    )
    .unwrap();
    let mut list = command(&root, &["skills", "list", "--json"]);
    expect(&root, "list/config_relative_library", &mut list);

    let clean = TempDir::new().unwrap();
    write_library_skill(&clean, "demo", "");
    for (name, value) in [
        ("SYMBRAIN_SKILLS_LIBRARY_DIR", "/different/library"),
        ("SYMBRAIN_SKILLS_BASE_DIR", "/different/base"),
        ("SYMSKILLS_LIBRARY_DIR", "relative/library"),
        ("SYMSKILLS_LIBRARY_DIR", ""),
    ] {
        let mut list = command(&clean, &["skills", "list", "--json"]);
        list.env(name, value);
        expect(&clean, &format!("list/env/{name}={value}"), &mut list);
    }
}
