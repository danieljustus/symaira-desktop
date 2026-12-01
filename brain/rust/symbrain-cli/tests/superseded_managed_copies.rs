//! `symdesk` and `symbrowse` ship with the release, so `symbrain setup` never
//! downloads them. A copy left in `~/.symaira/bin` by an older setup is
//! reported by `symbrain doctor` (never deleted) and loses against the copy
//! beside `symbrain` or on `PATH`.
#![cfg(unix)]

#[path = "../../test-support/coverage.rs"]
mod coverage;
#[path = "../../test-support/spawn_retrying_busy.rs"]
mod spawn_retrying_busy;

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use serde_json::Value;

struct Fixture {
    root: tempfile::TempDir,
}

impl Fixture {
    fn new() -> Self {
        let root = tempfile::tempdir().unwrap();
        for dir in [
            "home/.symaira/bin",
            "config",
            "data",
            "cache",
            "path",
            "project",
        ] {
            fs::create_dir_all(root.path().join(dir)).unwrap();
        }
        Self { root }
    }

    fn managed(&self) -> PathBuf {
        self.root.path().join("home/.symaira/bin")
    }

    fn path_dir(&self) -> PathBuf {
        self.root.path().join("path")
    }

    fn install(dir: &Path, name: &str) -> PathBuf {
        let path = dir.join(name);
        fs::write(&path, b"#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    /// Workers are looked up beside the running `symbrain` first. In the joined
    /// workspace `target/debug` also holds the real `symdesk`, which would
    /// supersede the fixture's copies, so the built binary runs from a private
    /// directory with nothing beside it. Other binaries (bundles) run as given.
    fn isolated(&self, binary: &Path) -> PathBuf {
        if binary != Path::new(env!("CARGO_BIN_EXE_symbrain")) {
            return binary.to_path_buf();
        }
        let dir = self.root.path().join("gateway");
        let copy = dir.join("symbrain");
        if !copy.exists() {
            fs::create_dir_all(&dir).unwrap();
            fs::copy(binary, &copy).unwrap();
        }
        copy
    }

    fn run(&self, binary: &Path, args: &[&str]) -> Output {
        let mut command = Command::new(self.isolated(binary));
        command
            .args(args)
            .env_clear()
            .envs(coverage::profile_environment())
            .env("HOME", self.root.path().join("home"))
            .env("XDG_CONFIG_HOME", self.root.path().join("config"))
            .env("XDG_DATA_HOME", self.root.path().join("data"))
            .env("XDG_CACHE_HOME", self.root.path().join("cache"))
            .env("PATH", self.path_dir())
            .env("LANG", "C.UTF-8")
            .env("TZ", "UTC")
            .current_dir(self.root.path().join("project"));
        spawn_retrying_busy::output(&mut command)
    }

    fn doctor_json(&self, binary: &Path) -> Value {
        let output = self.run(binary, &["doctor", "--json"]);
        assert!(output.status.success(), "{:?}", output.stderr);
        serde_json::from_slice(&output.stdout).unwrap()
    }
}

fn symbrain() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_symbrain"))
}

/// A copy of the real binary with workers beside it, as in a release bundle.
fn bundle(fixture: &Fixture, workers: &[&str]) -> PathBuf {
    let dir = fixture.root.path().join("bundle");
    fs::create_dir_all(&dir).unwrap();
    let copy = dir.join("symbrain");
    fs::copy(symbrain(), &copy).unwrap();
    for worker in workers {
        Fixture::install(&dir, worker);
    }
    copy.canonicalize().unwrap()
}

#[test]
fn doctor_without_managed_copies_has_no_superseded_section() {
    let fixture = Fixture::new();
    let report = fixture.doctor_json(&symbrain());
    assert!(report.get("superseded_cores").is_none(), "{report}");
    let names: Vec<_> = report["managed_cores"]
        .as_array()
        .unwrap()
        .iter()
        .map(|core| core["name"].as_str().unwrap())
        .collect();
    assert!(
        !names.contains(&"symdesk") && !names.contains(&"symbrowse"),
        "{names:?}"
    );
    let human = fixture.run(&symbrain(), &["doctor"]);
    assert!(!String::from_utf8_lossy(&human.stdout).contains("superseded"));
}

#[test]
fn doctor_reports_stale_managed_copies_and_prints_the_removal_command() {
    let fixture = Fixture::new();
    let stale_desk = Fixture::install(&fixture.managed(), "symdesk");
    fs::write(fixture.managed().join("symdesk.provenance.json"), b"{}").unwrap();
    let stale_browse = Fixture::install(&fixture.managed(), "symbrowse");
    let homebrew_desk = Fixture::install(&fixture.path_dir(), "symdesk");
    let symbrain = bundle(&fixture, &["symbrowse"]);
    let beside = symbrain.parent().unwrap().join("symbrowse");

    let report = fixture.doctor_json(&symbrain);
    let cores = report["superseded_cores"].as_array().unwrap();
    assert_eq!(cores.len(), 2, "{cores:?}");
    let desk = cores.iter().find(|core| core["name"] == "symdesk").unwrap();
    assert_eq!(desk["superseded"], true);
    assert_eq!(desk["path"], stale_desk.display().to_string());
    assert_eq!(desk["winner"], homebrew_desk.display().to_string());
    assert_eq!(desk["winner_origin"], "PATH");
    assert_eq!(
        desk["remove_command"],
        format!(
            "rm -f {} {}",
            stale_desk.display(),
            fixture.managed().join("symdesk.provenance.json").display()
        )
    );
    let browse = cores
        .iter()
        .find(|core| core["name"] == "symbrowse")
        .unwrap();
    assert_eq!(browse["winner"], beside.display().to_string());
    assert_eq!(browse["winner_origin"], "bundled beside symbrain");
    assert_eq!(
        browse["remove_command"],
        format!("rm -f {}", stale_browse.display())
    );

    let human = fixture.run(&symbrain, &["doctor"]);
    let text = String::from_utf8_lossy(&human.stdout);
    assert!(text.contains("superseded managed copies"), "{text}");
    assert!(
        text.lines().any(|line| line.contains("symdesk")
            && line.contains("is superseded by")
            && line.contains(&format!("remove it with: rm -f {}", stale_desk.display()))),
        "{text}"
    );

    for path in [&stale_desk, &stale_browse] {
        assert!(path.exists(), "doctor must never delete {}", path.display());
    }
    assert!(fixture.managed().join("symdesk.provenance.json").exists());
}

#[test]
fn doctor_keeps_a_managed_copy_that_is_the_only_one_and_suggests_homebrew() {
    let fixture = Fixture::new();
    let only = Fixture::install(&fixture.managed(), "symdesk");
    let report = fixture.doctor_json(&symbrain());
    let desk = &report["superseded_cores"][0];
    assert_eq!(desk["name"], "symdesk");
    assert_eq!(desk["superseded"], false);
    assert!(desk.get("remove_command").is_none());
    assert_eq!(
        desk["install_hint"],
        "brew install danieljustus/tap/symdesk"
    );
    assert!(only.exists());
}

#[test]
fn setup_never_downloads_symdesk_or_symbrowse() {
    let fixture = Fixture::new();
    // Current pins for the two remaining cores, so `--fix` never reaches the network.
    let manifest: Value =
        serde_json::from_str(include_str!("../../symbrain-managed/assets/manifest.json")).unwrap();
    for name in ["symcockpit", "symvault"] {
        let version = manifest["cores"][name]["version"]
            .as_str()
            .unwrap()
            .trim_start_matches('v');
        let path = fixture.managed().join(name);
        fs::write(
            &path,
            format!("#!/bin/sh\nprintf '{{\"version\":\"{version}\"}}\\n'\n"),
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    }
    fs::create_dir_all(fixture.root.path().join("config/symbrain")).unwrap();
    fs::write(
        fixture.root.path().join("config/symbrain/config.toml"),
        "[modules]\nbrowse = true\n",
    )
    .unwrap();

    let output = fixture.run(&symbrain(), &["setup", "--fix", "--json"]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{stderr}");
    let report: Value = serde_json::from_slice(&output.stdout).unwrap();
    let names: Vec<_> = report["results"]
        .as_array()
        .unwrap()
        .iter()
        .map(|result| result["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["symcockpit", "symvault"], "{report}");
    assert!(!fixture.managed().join("symdesk").exists());
    assert!(!fixture.managed().join("symbrowse").exists());
    assert!(
        stderr.contains("symbrowse is not downloaded any more")
            && stderr.contains("brew install danieljustus/tap/symbrain"),
        "{stderr}"
    );
}

fn marker_worker(dir: &Path, name: &str, marker: &str) -> PathBuf {
    let path = dir.join(name);
    fs::write(&path, format!("#!/bin/sh\nprintf '{marker}\\n'\n")).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    path
}

/// Upgrade path (R4): a copy an older `setup` left behind is reported and kept,
/// and the worker that runs is the one beside `symbrain`, not the stale one.
#[test]
fn upgrade_keeps_the_stale_copy_names_it_and_runs_the_bundled_sibling() {
    let fixture = Fixture::new();
    let stale = marker_worker(&fixture.managed(), "symbrowse", "stale-managed");
    let stale_desk = Fixture::install(&fixture.managed(), "symdesk");
    fs::create_dir_all(fixture.root.path().join("config/symbrain")).unwrap();
    fs::write(
        fixture.root.path().join("config/symbrain/config.toml"),
        "[modules]\nbrowse = true\n",
    )
    .unwrap();
    let symbrain = bundle(&fixture, &[]);
    let beside = marker_worker(symbrain.parent().unwrap(), "symbrowse", "bundled-sibling");

    // `symbrain browse` resolves the sibling first.
    let run = fixture.run(&symbrain, &["browse"]);
    assert_eq!(
        String::from_utf8_lossy(&run.stdout).trim(),
        "bundled-sibling"
    );

    // doctor names the sibling as the winner and keeps the stale copy.
    let report = fixture.doctor_json(&symbrain);
    let browse = report["superseded_cores"]
        .as_array()
        .unwrap()
        .iter()
        .find(|core| core["name"] == "symbrowse")
        .unwrap();
    assert_eq!(browse["winner"], beside.display().to_string());
    assert_eq!(browse["winner_origin"], "bundled beside symbrain");

    // setup --modules browse downloads nothing, says why and names the leftovers.
    {
        // Current pins for the two remaining cores, so `--fix` never reaches the network.
        let manifest: Value =
            serde_json::from_str(include_str!("../../symbrain-managed/assets/manifest.json"))
                .unwrap();
        for name in ["symcockpit", "symvault"] {
            let version = manifest["cores"][name]["version"]
                .as_str()
                .unwrap()
                .trim_start_matches('v');
            let path = fixture.managed().join(name);
            fs::write(
                &path,
                format!("#!/bin/sh\nprintf '{{\"version\":\"{version}\"}}\\n'\n"),
            )
            .unwrap();
            fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let args = ["setup", "--fix", "--json", "--modules", "browse"];
        let setup = fixture.run(&symbrain, &args);
        let stderr = String::from_utf8_lossy(&setup.stderr);
        assert!(
            stderr.contains("--modules is deprecated") && stderr.contains("ship with symbrain"),
            "{stderr}"
        );
        assert!(
            stderr.contains(&format!("leftover managed copy {}", stale.display()))
                && stderr.contains("remove it with: rm -f"),
            "{stderr}"
        );
        assert!(stderr.contains(&format!("leftover managed copy {}", stale_desk.display())));
    }
    assert!(
        stale.exists() && stale_desk.exists(),
        "user files are never deleted"
    );
    assert!(
        fs::read_to_string(&stale)
            .unwrap()
            .contains("stale-managed")
    );
}

/// Without a sibling or a PATH copy the stale managed worker stays the last resort.
#[test]
fn managed_copy_is_only_the_last_resort_for_a_worker() {
    let fixture = Fixture::new();
    marker_worker(&fixture.managed(), "symbrowse", "stale-managed");
    let run = fixture.run(&symbrain(), &["browse"]);
    assert_eq!(String::from_utf8_lossy(&run.stdout).trim(), "stale-managed");
    marker_worker(&fixture.path_dir(), "symbrowse", "homebrew-path");
    let run = fixture.run(&symbrain(), &["browse"]);
    assert_eq!(String::from_utf8_lossy(&run.stdout).trim(), "homebrew-path");
}

/// `symdesk` is not found through the managed manifest any more: the lookup is
/// the copy beside `symbrain`, then `PATH` (what a `desk` alias will use).
#[test]
fn symdesk_resolves_beside_symbrain_then_on_path_without_any_manifest_entry() {
    let manifest: Value =
        serde_json::from_str(include_str!("../../symbrain-managed/assets/manifest.json")).unwrap();
    assert!(manifest["cores"].get("symdesk").is_none());
    let table = symbrain_managed::superseded_cores().unwrap();
    assert!(table.iter().any(|core| core.binary == "symdesk"));
    let fixture = Fixture::new();
    Fixture::install(&fixture.managed(), "symdesk");
    let on_path = Fixture::install(&fixture.path_dir(), "symdesk");
    let symbrain = bundle(&fixture, &[]);
    let report = fixture.doctor_json(&symbrain);
    let desk = &report["superseded_cores"][0];
    assert_eq!(desk["winner"], on_path.display().to_string());
    let beside = Fixture::install(symbrain.parent().unwrap(), "symdesk");
    let report = fixture.doctor_json(&symbrain);
    assert_eq!(
        report["superseded_cores"][0]["winner"],
        beside.display().to_string()
    );
}

/// `--from-source` is a separate path that never reads the managed manifest: it
/// fails on its own diagnostics for a source tree without the Brain layout, and
/// never mentions downloads or leftover managed copies.
#[test]
fn from_source_stays_on_its_own_path() {
    let fixture = Fixture::new();
    Fixture::install(&fixture.managed(), "symbrowse");
    let source = fixture.root.path().join("not-a-brain-checkout");
    fs::create_dir_all(&source).unwrap();
    let output = fixture.run(
        &symbrain(),
        &[
            "setup",
            "--from-source",
            source.to_str().unwrap(),
            "--modules",
            "browse",
        ],
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(!output.status.success(), "{stderr}");
    assert!(
        stderr.starts_with("symbrain setup --from-source: "),
        "{stderr}"
    );
    assert!(
        !stderr.contains("download") && !stderr.contains("leftover"),
        "{stderr}"
    );
}

/// What `setup --from-source` publishes for one worker: the real writer
/// (`install_source`) produces binary and sidecar, with a marker script as payload.
fn source_build(fixture: &Fixture, name: &str, marker: &str) -> PathBuf {
    symbrain_managed::install_source(
        &fixture.managed(),
        name,
        format!("#!/bin/sh\nprintf '{marker}\\n'\n").as_bytes(),
        symbrain_managed::SourceOrigin {
            receiver_commit: "receiver123",
            module_dir: "browse",
            builder: b"native identity",
        },
    )
    .unwrap();
    fixture.managed().join(name)
}

/// `setup --from-source` installs a worker with a `brain-source` sidecar on
/// purpose: lookup keeps preferring it and doctor does not call it superseded.
#[test]
fn a_source_built_managed_worker_stays_preferred_and_unreported() {
    let fixture = Fixture::new();
    source_build(&fixture, "symbrowse", "source-build");
    let symbrain = bundle(&fixture, &[]);
    marker_worker(symbrain.parent().unwrap(), "symbrowse", "bundled-sibling");
    let run = fixture.run(&symbrain, &["browse"]);
    assert_eq!(String::from_utf8_lossy(&run.stdout).trim(), "source-build");
    let report = fixture.doctor_json(&symbrain);
    assert!(report.get("superseded_cores").is_none(), "{report}");
    // The source build stays visible in the module section, once.
    let modules = report["managed_modules"].as_array().unwrap();
    assert_eq!(modules.len(), 1, "{modules:?}");
    assert_eq!(modules[0]["binary"], "symbrowse");
}

/// A source-build sidecar only outranks the shipped copy while it still
/// describes the binary next to it; otherwise the sibling runs and doctor
/// reports the managed copy (and that its provenance is stale).
#[test]
fn a_tampered_source_build_loses_to_the_sibling_and_is_reported() {
    let fixture = Fixture::new();
    let managed = source_build(&fixture, "symbrowse", "source-build");
    fs::write(&managed, b"#!/bin/sh\nprintf 'swapped\\n'\n").unwrap();
    let symbrain = bundle(&fixture, &[]);
    marker_worker(symbrain.parent().unwrap(), "symbrowse", "bundled-sibling");
    let run = fixture.run(&symbrain, &["browse"]);
    assert_eq!(
        String::from_utf8_lossy(&run.stdout).trim(),
        "bundled-sibling"
    );
    let report = fixture.doctor_json(&symbrain);
    let leftover = &report["superseded_cores"][0];
    assert_eq!(leftover["name"], "symbrowse");
    assert_eq!(leftover["superseded"], true);
    assert_eq!(leftover["provenance_stale"], true, "{leftover}");
    assert!(managed.exists(), "doctor never deletes");
}

/// A leftover `symbrowse` is listed once (`superseded_cores`), not a second
/// time in `managed_modules`.
#[test]
fn a_leftover_symbrowse_is_listed_once() {
    let fixture = Fixture::new();
    let stale = Fixture::install(&fixture.managed(), "symbrowse");
    let symbrain = bundle(&fixture, &["symbrowse"]);
    let report = fixture.doctor_json(&symbrain);
    assert_eq!(report["superseded_cores"].as_array().unwrap().len(), 1);
    assert!(
        report
            .get("managed_modules")
            .and_then(Value::as_array)
            .is_none_or(Vec::is_empty),
        "{report}"
    );
    let human = fixture.run(&symbrain, &["doctor"]);
    let text = String::from_utf8_lossy(&human.stdout);
    let mentions = text
        .lines()
        .filter(|line| line.contains(&stale.display().to_string()))
        .count();
    assert_eq!(mentions, 1, "{text}");
}

/// Pins the two remaining managed cores to their current versions with stubs,
/// so a repair run never reaches the network.
fn pin_remaining_cores(fixture: &Fixture) {
    let manifest: Value =
        serde_json::from_str(include_str!("../../symbrain-managed/assets/manifest.json")).unwrap();
    for name in ["symcockpit", "symvault"] {
        let version = manifest["cores"][name]["version"]
            .as_str()
            .unwrap()
            .trim_start_matches('v');
        let path = fixture.managed().join(name);
        fs::write(
            &path,
            format!("#!/bin/sh\nprintf '{{\"version\":\"{version}\"}}\\n'\n"),
        )
        .unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

fn enable_browse(fixture: &Fixture) {
    fs::create_dir_all(fixture.root.path().join("config/symbrain")).unwrap();
    fs::write(
        fixture.root.path().join("config/symbrain/config.toml"),
        "[modules]\nbrowse = true\n",
    )
    .unwrap();
}

/// The "not found beside symbrain" note is for a worker that is nowhere: with a
/// shipped copy on PATH (Homebrew) setup stays silent about it.
#[test]
fn setup_does_not_claim_symbrowse_is_missing_when_it_is_on_path() {
    let fixture = Fixture::new();
    pin_remaining_cores(&fixture);
    enable_browse(&fixture);
    Fixture::install(&fixture.path_dir(), "symbrowse");
    let output = fixture.run(&symbrain(), &["setup", "--fix", "--json"]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{stderr}");
    assert!(!stderr.contains("not found beside symbrain"), "{stderr}");
    assert!(!stderr.contains("symbrowse"), "{stderr}");

    fs::remove_file(fixture.path_dir().join("symbrowse")).unwrap();
    let output = fixture.run(&symbrain(), &["setup", "--fix", "--json"]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert_eq!(
        stderr.matches("not found beside symbrain").count(),
        1,
        "{stderr}"
    );
}

/// `doctor --fix` prints the same leftover note as `setup`.
#[test]
fn doctor_fix_names_leftover_managed_copies_without_deleting_them() {
    let fixture = Fixture::new();
    pin_remaining_cores(&fixture);
    let stale = Fixture::install(&fixture.managed(), "symdesk");
    let desk = Fixture::install(&fixture.path_dir(), "symdesk");
    let output = fixture.run(&symbrain(), &["doctor", "--fix"]);
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(output.status.success(), "{stderr}");
    let note = format!(
        "leftover managed copy {} is superseded by {} (PATH)",
        stale.display(),
        desk.display()
    );
    assert!(stderr.contains(&note), "{stderr}");
    assert!(stderr.contains("remove it with: rm -f"), "{stderr}");
    assert!(stale.exists());
}
