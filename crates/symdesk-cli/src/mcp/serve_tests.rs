//! `serve_io`-level tests of an import that a transport failure cancels.
//!
//! The import takes its Paperless endpoint and token from the process
//! environment. A unit test cannot set that: the crate denies unsafe code and
//! the tests share one process. So each test starts a child copy of this test
//! binary, with the endpoint in the child's environment, and the child runs the
//! body. A body is a no-op unless the child marker is set, so a normal run only
//! starts the children.
#[path = "../../tests/support/paperless_fake.rs"]
mod paperless_fake;

use std::{
    collections::VecDeque,
    io::{self, BufRead, Read, Write},
    path::{Path, PathBuf},
    process::Command,
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use paperless_fake::{FakeSpec, PaperlessFake};
use serde_json::{Value, json};

use super::serve_io;

const CHILD_MARKER: &str = "SYMDESK_SERVE_IO_CHILD";
const CHILD_VAULT: &str = "SYMDESK_SERVE_IO_VAULT";
const TOKEN: &str = "serve-io-token-0123456789";
const DOCUMENTS: usize = 10;
/// The fake answers every request after this delay. The import makes five
/// listing and lookup requests before its first download, so ten documents take
/// at least 2.25 s; the stop comes at one second, in the middle of the downloads.
const DELAY_MS: u64 = 150;
const STOP_AFTER: Duration = Duration::from_millis(1000);
/// A child that has not finished by then is killed; every child body is far
/// quicker than this, and the OCR bound is one minute.
const CHILD_LIMIT: Duration = Duration::from_secs(170);

fn in_child() -> bool {
    std::env::var_os(CHILD_MARKER).is_some()
}

/// One scripted input step.
enum Step {
    Send(Vec<u8>),
    Pause(Duration),
    /// A read that fails: the transport's fatal read error.
    Fail,
    Eof,
}

/// A reader that plays its steps in order.
struct Script {
    steps: VecDeque<Step>,
    buffered: Vec<u8>,
    position: usize,
}

impl Script {
    fn new(steps: Vec<Step>) -> Self {
        Self {
            steps: steps.into(),
            buffered: Vec::new(),
            position: 0,
        }
    }
}

impl Read for Script {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        let available = self.fill_buf()?;
        let count = available.len().min(out.len());
        out[..count].copy_from_slice(&available[..count]);
        self.consume(count);
        Ok(count)
    }
}

impl BufRead for Script {
    fn fill_buf(&mut self) -> io::Result<&[u8]> {
        while self.position >= self.buffered.len() {
            match self.steps.pop_front() {
                Some(Step::Send(bytes)) => {
                    self.buffered = bytes;
                    self.position = 0;
                }
                Some(Step::Pause(time)) => thread::sleep(time),
                Some(Step::Fail) => return Err(io::Error::other("input could not be read")),
                Some(Step::Eof) | None => return Ok(&[]),
            }
        }
        Ok(&self.buffered[self.position..])
    }

    fn consume(&mut self, amount: usize) {
        self.position += amount;
    }
}

/// A writer that refuses one write, the one whose bytes contain `refused`, with
/// an error that is not EPIPE (a device error). Every other write is kept.
struct Refuse {
    written: Vec<u8>,
    refused: &'static [u8],
}

impl Write for Refuse {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        if data
            .windows(self.refused.len())
            .any(|window| window == self.refused)
        {
            return Err(io::Error::other("device not ready"));
        }
        self.written.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn frame(id: u64, method: &str, params: Value) -> Vec<u8> {
    format!(
        "{}\n",
        json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params})
    )
    .into_bytes()
}

fn import_call() -> Vec<u8> {
    frame(
        1,
        "tools/call",
        json!({"name": "import_paperless", "arguments": {}}),
    )
}

/// A request answered at once, while the import runs: its answer is the probe
/// that the refused write belongs to.
fn probe_call() -> Vec<u8> {
    frame(2, "tools/list", json!({}))
}

fn fake_instance() -> PaperlessFake {
    let rows: Vec<Value> = (1..=DOCUMENTS)
        .map(|id| {
            json!({
                "id": id,
                "title": format!("Serve {id}"),
                "original_file_name": format!("doc-{id}.txt"),
                "mime_type": "text/plain",
                "file_type": ".txt",
                "created": format!("2024-01-{id:02}T09:00:00Z"),
                "created_date": format!("2024-01-{id:02}"),
                "added": format!("2024-01-{id:02}T09:05:00Z"),
                "modified": format!("2024-01-{id:02}T09:10:00Z"),
                "page_count": 1,
            })
        })
        .collect();
    let files: serde_json::Map<String, Value> = (1..=DOCUMENTS)
        .map(|id| {
            (
                id.to_string(),
                json!({
                    "content_type": "text/plain; charset=utf-8",
                    "body": format!("Serve {id}\nmarker-serve-{id}\n"),
                }),
            )
        })
        .collect();
    let spec = json!({
        "token": TOKEN,
        "page_size": 100,
        "delay_ms": DELAY_MS,
        "documents": rows,
        "entities": {"tags": [], "correspondents": [], "document_types": [], "storage_paths": []},
        "files": files,
    });
    PaperlessFake::start(serde_json::from_value::<FakeSpec>(spec).expect("fake spec"))
}

/// Scratch directories of one parent test, removed when it ends.
struct Scratch(PathBuf);

impl Scratch {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "symdesk-serve-io-{label}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(root.join("home")).expect("scratch home");
        std::fs::create_dir_all(root.join("vault")).expect("scratch vault");
        std::fs::create_dir_all(root.join("tmp").join("bin")).expect("scratch tool directory");
        Self(root)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Runs the child body `test` against `fake` and returns the number of document
/// downloads the fake served. `prepare` sees the scratch temporary directory
/// (the child's `TMPDIR`; its `bin` subdirectory is the child's whole `PATH`
/// before the system directories) before the child starts. A child that runs
/// past `CHILD_LIMIT` is killed and the test fails.
fn run_child_on(fake: &PaperlessFake, test: &str, label: &str, prepare: &dyn Fn(&Path)) -> usize {
    let scratch = Scratch::new(label);
    let home = scratch.0.join("home");
    let tmp = scratch.0.join("tmp");
    prepare(&tmp);
    let path = format!("{}:/usr/bin:/bin", tmp.join("bin").display());
    let mut child = Command::new(std::env::current_exe().expect("the test binary"))
        .args(["--exact", test, "--nocapture", "--test-threads=1"])
        .env(CHILD_MARKER, "1")
        .env(CHILD_VAULT, scratch.0.join("vault"))
        .env("TMPDIR", &tmp)
        .env("PATH", path)
        .env("HOME", &home)
        .env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_DATA_HOME", home.join("data"))
        .env("SYMINGEST_PAPERLESS_BASE_URL", &fake.url)
        .env("PAPERLESS_TOKEN", TOKEN)
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("start the child test");
    let started = std::time::Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait().expect("poll the child") {
            break status;
        }
        if started.elapsed() > CHILD_LIMIT {
            let _ = child.kill();
            let _ = child.wait();
            panic!("child {test} ran past {CHILD_LIMIT:?}: the import did not return");
        }
        thread::sleep(Duration::from_millis(50));
    };
    let output = child.wait_with_output().expect("collect the child output");
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        status.success() && stdout.contains("1 passed"),
        "child {test} failed:\n{stdout}\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    fake.take()
        .iter()
        .filter(|line| line.contains("/download/"))
        .count()
}

fn run_child(test: &str, label: &str, prepare: &dyn Fn(&Path)) -> usize {
    run_child_on(&fake_instance(), test, label, prepare)
}

fn child_vault() -> String {
    let vault: PathBuf = std::env::var_os(CHILD_VAULT)
        .map(PathBuf::from)
        .expect("the parent names the vault");
    assert!(Path::new(&vault).is_dir(), "{}", vault.display());
    vault.to_string_lossy().into_owned()
}

/// The answer frame of request 1, and its tool result as JSON.
fn import_body(output: &[u8]) -> Value {
    let answer = import_answer(output);
    assert_ne!(answer["result"]["isError"], true, "{answer}");
    serde_json::from_str(
        answer["result"]["content"][0]["text"]
            .as_str()
            .expect("the answer text"),
    )
    .expect("the import answer is JSON")
}

/// The answer frame of request 1.
fn import_answer(output: &[u8]) -> Value {
    String::from_utf8_lossy(output)
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .find(|frame| frame["id"] == 1)
        .expect("the import answered")
}

/// The import answered with an interrupted, cancelled partial report that
/// covers fewer documents than the instance holds.
fn assert_import_cancelled(output: &[u8]) {
    let answer = import_answer(output);
    assert_ne!(answer["result"]["isError"], true, "{answer}");
    let body: Value = serde_json::from_str(
        answer["result"]["content"][0]["text"]
            .as_str()
            .expect("the answer text"),
    )
    .expect("the import answer is JSON");
    assert_eq!(body["interrupted"], true, "{body}");
    assert_eq!(body["reason"], "cancelled", "{body}");
    let handled: i64 = ["imported", "skipped", "failed"]
        .iter()
        .map(|key| body[*key].as_i64().unwrap_or_default())
        .sum();
    assert!(
        handled < DOCUMENTS as i64,
        "the import ran to the end: {body}"
    );
}

/// A fatal read error during an import raises the cancel flag: the import stops
/// at its next check, the answer says so, and the transport error is returned.
#[test]
fn a_fatal_read_error_cancels_a_running_import() {
    let downloads = run_child(
        "mcp::serve_tests::body_fatal_read_cancels_import",
        "fatal-read",
        &|_| {},
    );
    assert!(
        downloads < DOCUMENTS,
        "{downloads} downloads of {DOCUMENTS}"
    );
}

#[test]
fn body_fatal_read_cancels_import() {
    if !in_child() {
        return;
    }
    let input = Script::new(vec![
        Step::Send(import_call()),
        Step::Pause(STOP_AFTER),
        Step::Fail,
    ]);
    let (output, result) = serve_io(input, Vec::new(), Some(child_vault()), true);
    let error = result.expect_err("the fatal read error is the call's error");
    assert!(error.to_string().contains("read error"), "{error}");
    assert_import_cancelled(&output);
}

/// A write error that is not EPIPE, raised while an import runs, raises the
/// cancel flag the same way.
#[test]
fn a_non_epipe_write_error_cancels_a_running_import() {
    let downloads = run_child(
        "mcp::serve_tests::body_write_error_cancels_import",
        "write-error",
        &|_| {},
    );
    assert!(
        downloads < DOCUMENTS,
        "{downloads} downloads of {DOCUMENTS}"
    );
}

#[test]
fn body_write_error_cancels_import() {
    if !in_child() {
        return;
    }
    let input = Script::new(vec![
        Step::Send(import_call()),
        Step::Pause(STOP_AFTER),
        Step::Send(probe_call()),
        Step::Eof,
    ]);
    let writer = Refuse {
        written: Vec::new(),
        refused: b"\"id\":2,",
    };
    let (writer, result) = serve_io(input, writer, Some(child_vault()), true);
    let error = result.expect_err("the refused write is the call's error");
    assert!(error.to_string().contains("device not ready"), "{error}");
    assert_import_cancelled(&writer.written);
}

/// Residue of killed imports in the temporary directory: an old residue file is
/// removed by the next import, a young one, a link and a foreign name are kept.
#[test]
fn an_import_removes_old_residue_from_the_temporary_directory() {
    let downloads = run_child(
        "mcp::serve_tests::body_import_sweeps_residue",
        "residue",
        &|tmp| {
            let old = tmp.join("symingest-import-501.tmp.pdf");
            std::fs::write(&old, b"%PDF-1.4 killed download").expect("old residue");
            let an_hour_ago = SystemTime::now() - Duration::from_secs(3600);
            std::fs::File::options()
                .write(true)
                .open(&old)
                .expect("reopen")
                .set_modified(SystemTime::now() - Duration::from_secs(7 * 3600))
                .expect("age the residue");
            std::fs::write(tmp.join("symingest-import-502.tmp"), b"young").expect("young");
            std::fs::File::options()
                .write(true)
                .open(tmp.join("symingest-import-502.tmp"))
                .expect("reopen young")
                .set_modified(an_hour_ago)
                .expect("age the young residue");
            std::fs::write(tmp.join("keep.pdf"), b"target").expect("link target");
            std::os::unix::fs::symlink(tmp.join("keep.pdf"), tmp.join("symingest-import-503.tmp"))
                .expect("link");
            std::fs::File::options()
                .write(true)
                .open(tmp.join("keep.pdf"))
                .expect("reopen target")
                .set_modified(SystemTime::now() - Duration::from_secs(7 * 3600))
                .expect("age the target");
            std::fs::write(tmp.join("symingest-import-notes.txt"), b"foreign").expect("foreign");
        },
    );
    assert_eq!(downloads, 0, "a dry run downloads nothing");
}

#[test]
fn body_import_sweeps_residue() {
    if !in_child() {
        return;
    }
    let input = Script::new(vec![
        Step::Send(frame(
            1,
            "tools/call",
            json!({"name": "import_paperless", "arguments": {"dry_run": true}}),
        )),
        Step::Eof,
    ]);
    let (output, result) = serve_io(input, Vec::new(), Some(child_vault()), true);
    result.expect("the import ends");
    let answer = import_answer(&output);
    assert_ne!(answer["result"]["isError"], true, "{answer}");
    let tmp = std::env::temp_dir();
    assert!(
        std::fs::symlink_metadata(tmp.join("symingest-import-501.tmp.pdf")).is_err(),
        "the old residue is removed"
    );
    assert!(
        tmp.join("symingest-import-502.tmp").exists(),
        "the young residue stays"
    );
    assert!(
        std::fs::symlink_metadata(tmp.join("symingest-import-503.tmp")).is_ok(),
        "the link stays"
    );
    assert!(tmp.join("keep.pdf").exists(), "the link target stays");
    assert!(
        tmp.join("symingest-import-notes.txt").exists(),
        "a foreign name stays"
    );
}

/// One document, a PNG: its OCR is the only work the import does for it.
fn png_instance() -> PaperlessFake {
    let spec = json!({
        "token": TOKEN,
        "page_size": 100,
        "documents": [{
            "id": 1,
            "title": "Scan",
            "original_file_name": "scan.png",
            "mime_type": "image/png",
            "file_type": ".png",
            "created": "2024-01-01T09:00:00Z",
            "created_date": "2024-01-01",
            "added": "2024-01-01T09:05:00Z",
            "modified": "2024-01-01T09:10:00Z",
            "page_count": 1,
        }],
        "entities": {"tags": [], "correspondents": [], "document_types": [], "storage_paths": []},
        "files": {"1": {"content_type": "image/png", "body": "scan-bytes\n"}},
    });
    PaperlessFake::start(serde_json::from_value::<FakeSpec>(spec).expect("fake spec"))
}

/// The OCR of an import document is bounded: a tesseract that never returns is
/// killed at the one-minute floor of the budget, and the call answers at its
/// deadline instead of waiting for the OCR.
#[test]
fn an_import_bounds_the_ocr_of_each_document() {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    // Outside the child's scratch tree, which the helper removes before the
    // survivors are looked up.
    let probe = std::env::temp_dir().join(format!(
        "symdesk-import-ocr-probe-{}-{nanos}",
        std::process::id()
    ));
    std::fs::create_dir_all(&probe).expect("probe directory");
    let downloads = run_child_on(
        &png_instance(),
        "mcp::serve_tests::body_import_bounds_ocr",
        "ocr-bound",
        &|tmp| {
            // The wrapper is not exec'ed: its helper shell inherits the output
            // pipes and starts a `sleep`. The wrapper's pid is also its process
            // group id; the pid of the `sleep` is recorded too, so a survivor is
            // found by pid and by group, whatever its command line says.
            let tool = tmp.join("bin").join("tesseract");
            let script = format!(
                "#!/bin/sh\n\
                 if [ \"$1\" = \"--list-langs\" ]; then\n\
                   printf 'List of available languages (2):\\neng\\ndeu\\n'\n\
                   exit 0\n\
                 fi\n\
                 echo $$ > '{dir}/wrapper.pid'\n\
                 sh -c 'sleep 200 & echo $! > \"{dir}/sleep.pid\"; wait' &\n\
                 wait\n",
                dir = probe.display()
            );
            std::fs::write(&tool, script).expect("fake tesseract");
            std::fs::set_permissions(&tool, std::os::unix::fs::PermissionsExt::from_mode(0o755))
                .expect("executable");
        },
    );
    let pid = |name: &str| -> u32 {
        std::fs::read_to_string(probe.join(name))
            .unwrap_or_else(|error| panic!("the fake OCR child never started ({name}): {error}"))
            .trim()
            .parse()
            .expect("a pid")
    };
    let (wrapper, sleep) = (pid("wrapper.pid"), pid("sleep.pid"));
    let left = import_probe_survivors(wrapper, sleep);
    let _ = std::process::Command::new("kill")
        .args(["-KILL", "--", &format!("-{wrapper}")])
        .stderr(std::process::Stdio::null())
        .status();
    let _ = std::fs::remove_dir_all(&probe);
    assert!(downloads <= 1, "{downloads} downloads of one document");
    assert_eq!(
        left,
        Vec::<String>::new(),
        "the OCR helper survived the timeout"
    );
}

/// What is left of the fake OCR child once the bound has ended the OCR: the
/// wrapper, its `sleep` and every process of the wrapper's group. A process that
/// is still being killed gets a short grace.
fn import_probe_survivors(wrapper: u32, sleep: u32) -> Vec<String> {
    let until = Instant::now() + Duration::from_secs(5);
    loop {
        let output = std::process::Command::new("ps")
            .args(["-A", "-o", "pid=,pgid=,command="])
            .output()
            .expect("ps");
        let found: Vec<String> = String::from_utf8_lossy(&output.stdout)
            .lines()
            .filter(|line| {
                let mut fields = line.split_whitespace();
                let pid = fields.next().and_then(|f| f.parse::<u32>().ok());
                let group = fields.next().and_then(|f| f.parse::<u32>().ok());
                pid == Some(wrapper) || pid == Some(sleep) || group == Some(wrapper)
            })
            .map(str::to_owned)
            .collect();
        if found.is_empty() || Instant::now() >= until {
            return found;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn body_import_bounds_ocr() {
    if !in_child() {
        return;
    }
    let started = Instant::now();
    let input = Script::new(vec![
        Step::Send(frame(
            1,
            "tools/call",
            json!({"name": "import_paperless", "arguments": {"deadline_seconds": 1}}),
        )),
        Step::Eof,
    ]);
    let (output, result) = serve_io(input, Vec::new(), Some(child_vault()), true);
    result.expect("the call ends");
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_secs(120),
        "the call waited {elapsed:?} for the OCR"
    );
    let body = import_body(&output);
    assert_eq!(body["reason"], "deadline", "{body}");
    assert_eq!(body["imported"], 0, "{body}");
}
