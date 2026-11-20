//! A SIGINT or SIGTERM sent to `symdesk` stops the OCR children it started.
//!
//! Each OCR child leads a process group of its own (`symdesk_ingest::ocr`), so
//! the terminal's Ctrl-C reaches `symdesk` only. `symdesk mcp` and
//! `symdesk paperless migrate` therefore have to stop the children themselves.
//! symdesk then dies BY the signal (the frozen Go contract,
//! `signals-process.json`), not with an exit status. These tests start the real
//! binary with a fake `tesseract` on `PATH`. The fake
//! is a non-exec `sh` wrapper that runs a helper (`sh`, which runs `sleep`) in the
//! background, so a survivor is a process of the child's group, not the wrapper
//! alone. Each process writes its pid to a file; a survivor is looked up by pid
//! and by process group, not by a marker in argv.
#![cfg(unix)]
#![deny(unsafe_code)]

#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "support/mcp_client.rs"]
mod mcp_client;
#[path = "support/paperless_fake.rs"]
mod paperless_fake;

use std::{
    fs,
    io::Write,
    os::unix::{fs::PermissionsExt, process::ExitStatusExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};

use mcp_client::Sandbox;
use paperless_fake::{FakeSpec, PaperlessFake};
use serde_json::{Value, json};

const TOKEN: &str = "fake-paperless-token-0123456789";
/// How long the fake OCR child sleeps: far past every wait below.
const SLEEP_SECONDS: u32 = 300;
const START_LIMIT: Duration = Duration::from_secs(60);
const EXIT_LIMIT: Duration = Duration::from_secs(30);
const GONE_LIMIT: Duration = Duration::from_secs(10);

/// The processes the fake OCR child starts, by pid file.
struct Probe {
    dir: PathBuf,
}

impl Probe {
    fn new(root: &Path) -> Self {
        let dir = root.join("probe");
        fs::create_dir_all(&dir).expect("probe directory");
        Self { dir }
    }

    /// A fake tesseract in `<root>/bin`. It answers the language list at once.
    /// For an OCR it records its own pid (also its group id), starts a helper
    /// shell in the background that records the pid of its `sleep`, and waits;
    /// the wrapper is not exec'ed.
    fn install(&self, root: &Path) -> PathBuf {
        let bin = root.join("bin");
        fs::create_dir_all(&bin).expect("tool directory");
        let path = bin.join("tesseract");
        let probe = self.dir.display();
        let script = format!(
            "#!/bin/sh\n\
             if [ \"$1\" = \"--list-langs\" ]; then\n\
               printf 'List of available languages (2):\\neng\\ndeu\\n'\n\
               exit 0\n\
             fi\n\
             echo $$ > '{probe}/wrapper.pid'\n\
             sh -c 'sleep {SLEEP_SECONDS} & echo $! > \"{probe}/sleep.pid\"; wait' &\n\
             wait\n"
        );
        fs::write(&path, script).expect("fake tesseract");
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("executable");
        bin
    }

    fn pid(&self, name: &str) -> Option<u32> {
        fs::read_to_string(self.dir.join(name))
            .ok()?
            .trim()
            .parse()
            .ok()
    }

    /// The wrapper's pid (its group id) and the `sleep`'s, once both exist.
    fn started(&self) -> Option<(u32, u32)> {
        Some((self.pid("wrapper.pid")?, self.pid("sleep.pid")?))
    }

    fn wait_started(&self) -> (u32, u32) {
        let until = Instant::now() + START_LIMIT;
        while Instant::now() < until {
            if let Some(pids) = self.started() {
                return pids;
            }
            thread::sleep(Duration::from_millis(50));
        }
        panic!("the fake OCR child did not start");
    }
}

/// Kills the group of the fake child, so a failing test leaves no process.
struct GroupCleanup(Option<u32>);

impl Drop for GroupCleanup {
    fn drop(&mut self) {
        if let Some(group) = self.0 {
            let _ = Command::new("kill")
                .args(["-KILL", "--", &format!("-{group}")])
                .stderr(Stdio::null())
                .status();
        }
    }
}

/// Whether the process `pid` exists.
fn alive(pid: u32) -> bool {
    let output = Command::new("ps")
        .args(["-p", &pid.to_string(), "-o", "pid="])
        .output()
        .expect("ps");
    !String::from_utf8_lossy(&output.stdout).trim().is_empty()
}

fn group_members(group: u32) -> Vec<String> {
    let output = Command::new("ps")
        .args(["-A", "-o", "pid=,pgid=,command="])
        .output()
        .expect("ps");
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .filter(|line| {
            let mut fields = line.split_whitespace();
            fields.next();
            fields.next().and_then(|g| g.parse::<u32>().ok()) == Some(group)
        })
        .map(str::to_owned)
        .collect()
}

/// What of the fake OCR child is still there: the wrapper, the `sleep` and every
/// process in the wrapper's group.
fn survivors(wrapper: u32, sleep: u32) -> Vec<String> {
    let mut left = group_members(wrapper);
    if alive(wrapper) {
        left.push(format!("wrapper {wrapper}"));
    }
    if alive(sleep) {
        left.push(format!("sleep {sleep}"));
    }
    left
}

fn assert_children_gone(wrapper: u32, sleep: u32) {
    let until = Instant::now() + GONE_LIMIT;
    let mut left = survivors(wrapper, sleep);
    while !left.is_empty() && Instant::now() < until {
        thread::sleep(Duration::from_millis(50));
        left = survivors(wrapper, sleep);
    }
    assert_eq!(
        left,
        Vec::<String>::new(),
        "an OCR child process outlived symdesk"
    );
}

fn signal(child: &Child, name: &str) {
    let status = Command::new("kill")
        .args([&format!("-{name}"), &child.id().to_string()])
        .status()
        .expect("kill");
    assert!(status.success(), "could not send {name}");
}

/// The number of the signal `name`.
fn number_of(name: &str) -> i32 {
    match name {
        "INT" => 2,
        "TERM" => 15,
        other => panic!("no signal {other}"),
    }
}

fn assert_exits(child: &mut Child, number: i32) {
    let until = Instant::now() + EXIT_LIMIT;
    while Instant::now() < until {
        if let Some(status) = child.try_wait().expect("poll symdesk") {
            // Death BY the signal (WIFSIGNALED), as Go's default action ends
            // `symdesk mcp`; an exit status of 128 + signal would not be.
            assert_eq!(
                (status.signal(), status.code()),
                (Some(number), None),
                "{status:?}"
            );
            return;
        }
        thread::sleep(Duration::from_millis(50));
    }
    let _ = child.kill();
    let _ = child.wait();
    panic!("symdesk did not exit {EXIT_LIMIT:?} after the signal");
}

/// The fake tool directory, then the system directories (`sh` and `sleep`).
fn path_with(bin: &Path) -> String {
    format!("{}:/usr/bin:/bin", bin.display())
}

fn png(dir: &Path) -> PathBuf {
    let path = dir.join("scan.png");
    fs::write(&path, b"\x89PNG\r\n\x1a\n not a real image").expect("image");
    path
}

/// `symdesk mcp`: an `ingest_file` call runs the fake OCR; the signal arrives
/// while it runs.
fn mcp_case(label: &str, name: &str) {
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let source = png(&sandbox.root.join("cwd"));
    let mut command = sandbox.command(&[
        "--vault",
        vault.to_str().expect("utf-8 vault"),
        "mcp",
        "--allow-write",
    ]);
    command
        .env("PATH", path_with(&bin))
        .env(
            "SYMDESK_SIDECAR",
            sandbox.root.join("data").join("sidecar.db"),
        )
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut child = command.spawn().expect("start symdesk mcp");
    let mut stdin = child.stdin.take().expect("stdin");
    let request = json!({
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": {"name": "ingest_file", "arguments": {"source_path": source.to_str().unwrap()}}
    });
    writeln!(stdin, "{request}").expect("send the call");
    stdin.flush().expect("flush");

    let (wrapper, sleep) = probe.wait_started();
    let _cleanup = GroupCleanup(Some(wrapper));
    signal(&child, name);
    assert_exits(&mut child, number_of(name));
    assert_children_gone(wrapper, sleep);
    drop(stdin);
}

#[test]
fn mcp_sigint_stops_the_ocr_children() {
    mcp_case("shutdown-mcp-int", "INT");
}

#[test]
fn mcp_sigterm_stops_the_ocr_children() {
    mcp_case("shutdown-mcp-term", "TERM");
}

fn image_instance() -> PaperlessFake {
    let rows: Vec<Value> = vec![json!({
        "id": 1,
        "title": "Scan",
        "original_file_name": "scan.png",
        "mime_type": "image/png",
        "file_type": ".png",
        "created": "2024-01-02T09:00:00Z",
        "created_date": "2024-01-02",
        "added": "2024-01-02T09:05:00Z",
        "modified": "2024-01-02T09:10:00Z",
        "page_count": 1,
    })];
    PaperlessFake::start(
        serde_json::from_value::<FakeSpec>(json!({
            "token": TOKEN,
            "documents": rows,
            "entities": {"tags": [], "correspondents": [], "document_types": [], "storage_paths": []},
            "files": {"1": {"content_type": "image/png", "body": "PNG not a real image\n"}},
        }))
        .expect("fake spec"),
    )
}

/// `symdesk paperless migrate`: the one image document runs the fake OCR; the
/// signal arrives while it runs.
fn migrate_case(label: &str, name: &str) {
    let fake = image_instance();
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let mut command = sandbox.command(&[
        "paperless",
        "migrate",
        "--base-url",
        fake.url.as_str(),
        "--token",
        TOKEN,
    ]);
    command
        .env("PATH", path_with(&bin))
        .env("SYMINGEST_VAULT", &vault)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut child = command.spawn().expect("start symdesk paperless migrate");

    let (wrapper, sleep) = probe.wait_started();
    let _cleanup = GroupCleanup(Some(wrapper));
    signal(&child, name);
    assert_exits(&mut child, number_of(name));
    assert_children_gone(wrapper, sleep);
}

#[test]
fn paperless_migrate_sigint_stops_the_ocr_children() {
    migrate_case("shutdown-migrate-int", "INT");
}

#[test]
fn paperless_migrate_sigterm_stops_the_ocr_children() {
    migrate_case("shutdown-migrate-term", "TERM");
}
