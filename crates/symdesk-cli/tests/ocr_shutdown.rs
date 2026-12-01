//! A SIGINT or SIGTERM sent to `symdesk` stops the OCR children it started.
//!
//! Each OCR child leads a process group of its own (`symdesk_ingest::ocr`), so
//! the terminal's Ctrl-C reaches `symdesk` only. Every command that runs OCR
//! (`symdesk mcp`, `symdesk paperless migrate`, `symdesk ingest <file>`,
//! `symdesk ingest reocr`, `symdesk mail fetch`) therefore has to stop the children
//! itself. `worker` and `events` end gracefully (exit 0, recorded) and are covered
//! by `signals.rs`, `worker` with an OCR child as well. `serve --local-worker` ends
//! gracefully too (exit 0, recorded), but its worker thread is not joined, so its
//! case is here: the OCR child it runs must be gone when it has exited.
//! The other commands die BY the signal (the frozen Go contract,
//! `signals-process.json`), not with an exit status. These tests start the real
//! binary with a fake `tesseract` on `PATH`. The fake
//! is a non-exec `sh` wrapper that runs a helper (`sh`, which runs `sleep`) in the
//! background, so a survivor is a process of the child's group, not the wrapper
//! alone. Each process writes its pid to a file; a survivor is looked up by pid
//! and by process group, not by a marker in argv.
#![cfg(unix)]
#![deny(unsafe_code)]

#[path = "../../test-support/escape_group.rs"]
mod escape_group;
#[path = "../../test-support/process_env.rs"]
mod process_env;

#[path = "../../symdesk-ingest/tests/support/imap_server.rs"]
mod imap_server;
#[path = "support/mcp_client.rs"]
mod mcp_client;
#[path = "support/paperless_fake.rs"]
mod paperless_fake;

use std::{
    fs,
    io::{Read, Write},
    net::{TcpListener, TcpStream},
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

    /// A fake tesseract in `<root>/bin`. It answers the language list at once, and
    /// an OCR at once too while `<probe>/fast` exists (to set a document up).
    /// For a slow OCR it records its own pid (also its group id), starts a helper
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
             if [ -e '{probe}/fast' ]; then\n\
               echo 'scan text'\n\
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
            // The group first (a fake child leads it), then the pid alone: a helper
            // that left the group (`escape_group`) is its own leader, or sits in the
            // group `setsid` created.
            let _ = Command::new("kill")
                .args(["-KILL", "--", &format!("-{group}")])
                .stderr(Stdio::null())
                .status();
            let _ = Command::new("kill")
                .args(["-KILL", "--", &group.to_string()])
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

/// `symdesk <args>` with the fake tool directory first on `PATH`, the vault and
/// sidecar inside the sandbox, no stdin and no output.
fn cli_command(sandbox: &Sandbox, bin: &Path, args: &[&str]) -> Command {
    let mut command = sandbox.command(args);
    command
        .env("PATH", path_with(bin))
        .env("SYMINGEST_VAULT", sandbox.root.join("vault"))
        .env(
            "SYMDESK_SIDECAR",
            sandbox.root.join("data").join("sidecar.db"),
        )
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    command
}

fn spawn_cli(sandbox: &Sandbox, bin: &Path, args: &[&str]) -> Child {
    cli_command(sandbox, bin, args)
        .spawn()
        .expect("start symdesk")
}

/// Runs the fake OCR child's wait, the signal and the three assertions.
fn signal_while_ocr_runs(probe: &Probe, child: &mut Child, name: &str) {
    let (wrapper, sleep) = probe.wait_started();
    let _cleanup = GroupCleanup(Some(wrapper));
    signal(child, name);
    assert_exits(child, number_of(name));
    assert_children_gone(wrapper, sleep);
}

/// `symdesk ingest <file>`: the image runs the fake OCR; the signal arrives while it
/// runs.
fn ingest_case(label: &str, name: &str) {
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let source = png(&sandbox.root.join("cwd"));
    let mut child = spawn_cli(
        &sandbox,
        &bin,
        &[
            "--vault",
            vault.to_str().expect("utf-8 vault"),
            "ingest",
            source.to_str().expect("utf-8 source"),
        ],
    );
    signal_while_ocr_runs(&probe, &mut child, name);
}

#[test]
fn ingest_sigint_stops_the_ocr_children() {
    ingest_case("shutdown-ingest-int", "INT");
}

#[test]
fn ingest_sigterm_stops_the_ocr_children() {
    ingest_case("shutdown-ingest-term", "TERM");
}

/// `symdesk ingest reocr --document-id 1`: a first, fast `ingest` creates the
/// document and archives its original; the re-OCR then runs the slow fake.
fn reocr_case(label: &str, name: &str) {
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let vault_arg = vault.to_str().expect("utf-8 vault");
    let source = png(&sandbox.root.join("cwd"));
    fs::write(probe.dir.join("fast"), b"").expect("fast marker");
    let mut first = spawn_cli(
        &sandbox,
        &bin,
        &[
            "--vault",
            vault_arg,
            "ingest",
            source.to_str().expect("utf-8 source"),
        ],
    );
    let status = first.wait().expect("the first ingest ends");
    assert!(status.success(), "the setting-up ingest failed: {status:?}");
    fs::remove_file(probe.dir.join("fast")).expect("remove the fast marker");

    let mut child = spawn_cli(
        &sandbox,
        &bin,
        &[
            "--vault",
            vault_arg,
            "ingest",
            "reocr",
            "--document-id",
            "1",
        ],
    );
    signal_while_ocr_runs(&probe, &mut child, name);
}

#[test]
fn ingest_reocr_sigint_stops_the_ocr_children() {
    reocr_case("shutdown-reocr-int", "INT");
}

#[test]
fn ingest_reocr_sigterm_stops_the_ocr_children() {
    reocr_case("shutdown-reocr-term", "TERM");
}

/// A MIME message with the image as its one attachment.
fn mail_with_png() -> Vec<u8> {
    use base64::Engine as _;
    let attachment =
        base64::engine::general_purpose::STANDARD.encode(b"\x89PNG\r\n\x1a\n not a real image");
    format!(
        "From: Alice Sender <alice@example.test>\r\nTo: bob@example.test\r\n\
         Subject: Scan\r\nMessage-ID: <m@x>\r\nMIME-Version: 1.0\r\n\
         Content-Type: multipart/mixed; boundary=\"B1\"\r\n\r\n\
         --B1\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nSee attached.\r\n\
         --B1\r\nContent-Type: image/png\r\nContent-Transfer-Encoding: base64\r\n\
         Content-Disposition: attachment; filename=\"scan.png\"\r\n\r\n{attachment}\r\n\
         --B1--\r\n"
    )
    .into_bytes()
}

/// `symdesk mail fetch`: a scripted loopback IMAP server (the recorded one of the
/// ingest crate) serves one message with an image attachment; the fetch ingests it
/// through the fake OCR, and the signal arrives while that runs.
fn mail_fetch_case(label: &str, name: &str) {
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let mut folders = std::collections::BTreeMap::new();
    folders.insert(
        "INBOX".to_owned(),
        imap_server::Folder {
            uid_validity: 7,
            uid_next: 0,
            no_uid_next: false,
            messages: vec![imap_server::Msg {
                uid: 1,
                flags: Vec::new(),
                message_id: "<m@x>".to_owned(),
                no_envelope: false,
                raw: mail_with_png(),
            }],
        },
    );
    let mut server = imap_server::Server::start(imap_server::Spec {
        password: "s3cret-pass".to_owned(),
        caps: "MOVE UIDPLUS".to_owned(),
        folders,
        ..imap_server::Spec::default()
    });
    let config_dir = sandbox.root.join("config").join("symingest");
    fs::create_dir_all(&config_dir).expect("config directory");
    fs::write(
        config_dir.join("config.toml"),
        format!(
            "[[imap_accounts]]\nhost = \"127.0.0.1\"\nport = {}\nusername = \"user@example.test\"\n\
             password_secret = \"env://MAILPORT_PW\"\nfolder = \"INBOX\"\n",
            server.addr.port()
        ),
    )
    .expect("mail configuration");
    let mut command = sandbox.command(&[
        "--vault",
        vault.to_str().expect("utf-8 vault"),
        "mail",
        "fetch",
    ]);
    command
        .env("PATH", path_with(&bin))
        .env("SYMINGEST_VAULT", &vault)
        .env(
            "SYMDESK_SIDECAR",
            sandbox.root.join("data").join("sidecar.db"),
        )
        .env("MAILPORT_PW", "s3cret-pass")
        // The scripted server's certificate is signed by this throw-away CA.
        .env("SSL_CERT_FILE", imap_server::tls_dir().join("ca.pem"))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut child = command.spawn().expect("start symdesk mail fetch");
    signal_while_ocr_runs(&probe, &mut child, name);
    server.close();
}

#[test]
fn mail_fetch_sigint_stops_the_ocr_children() {
    mail_fetch_case("shutdown-mail-int", "INT");
}

#[test]
fn mail_fetch_sigterm_stops_the_ocr_children() {
    mail_fetch_case("shutdown-mail-term", "TERM");
}

/// A second signal during the wait for the OCR children ends the process at once.
/// The fake OCR child starts a helper that leaves the group
/// (`crates/test-support/escape_group.rs`) and keeps the output pipes open, so after
/// the group kill the run still waits for the pipes (2 seconds). TERM starts the
/// stop; INT, sent as soon as the wrapper is gone, must end it by SIGINT well before
/// that wait is over.
#[test]
fn a_second_signal_ends_the_wait_at_once() {
    let sandbox = Sandbox::new("shutdown-second");
    let probe = Probe::new(&sandbox.root);
    let bin = sandbox.root.join("bin");
    fs::create_dir_all(&bin).expect("tool directory");
    let path = bin.join("tesseract");
    let dir = probe.dir.display();
    let escape = escape_group::install(&probe.dir, SLEEP_SECONDS, "sleep.pid");
    let script = format!(
        "#!/bin/sh\n\
         if [ \"$1\" = \"--list-langs\" ]; then\n\
           printf 'List of available languages (2):\\neng\\ndeu\\n'\n\
           exit 0\n\
         fi\n\
         echo $$ > '{dir}/wrapper.pid'\n\
         '{}' &\n\
         wait\n",
        escape.display()
    );
    fs::write(&path, script).expect("fake tesseract");
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).expect("executable");
    let vault = sandbox.root.join("vault");
    let source = png(&sandbox.root.join("cwd"));
    let mut child = spawn_cli(
        &sandbox,
        &bin,
        &[
            "--vault",
            vault.to_str().expect("utf-8 vault"),
            "ingest",
            source.to_str().expect("utf-8 source"),
        ],
    );
    let (wrapper, sleep) = probe.wait_started();
    let _wrapper_cleanup = GroupCleanup(Some(wrapper));
    let _sleep_cleanup = GroupCleanup(Some(sleep));

    signal(&child, "TERM");
    let until = Instant::now() + GONE_LIMIT;
    while alive(wrapper) && Instant::now() < until {
        thread::sleep(Duration::from_millis(5));
    }
    assert!(!alive(wrapper), "the first signal did not kill the wrapper");
    let second = Instant::now();
    signal(&child, "INT");
    assert_exits(&mut child, number_of("INT"));
    let waited = second.elapsed();
    assert!(
        waited < Duration::from_millis(1500),
        "the second signal did not shorten the wait: {waited:?}"
    );
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .expect("bind a free port")
        .local_addr()
        .expect("local address")
        .port()
}

/// Queues an OCR job on the server the way a client does: a multipart upload.
fn upload(port: u16, token: &str) -> Result<(), String> {
    let boundary = "ocr-shutdown-boundary";
    let mut body = format!(
        "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"scan.png\"\r\n\
         Content-Type: image/png\r\n\r\n"
    )
    .into_bytes();
    body.extend_from_slice(b"\x89PNG\r\n\x1a\n not a real image");
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let head = format!(
        "POST /api/v1/ingest HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\
         Authorization: Bearer {token}\r\n\
         Content-Type: multipart/form-data; boundary={boundary}\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let mut stream =
        TcpStream::connect(("127.0.0.1", port)).map_err(|e| format!("connect to serve: {e}"))?;
    stream
        .write_all(head.as_bytes())
        .map_err(|e| format!("send the head: {e}"))?;
    stream
        .write_all(&body)
        .map_err(|e| format!("send the upload: {e}"))?;
    let mut reply = String::new();
    stream
        .read_to_string(&mut reply)
        .map_err(|e| format!("read the reply: {e}"))?;
    if reply.starts_with("HTTP/1.1 202") {
        Ok(())
    } else {
        Err(format!("the upload was not accepted: {reply}"))
    }
}

/// `symdesk serve --local-worker`: the worker thread leases the uploaded image and
/// runs the fake OCR; the signal arrives while it runs. `serve` ends gracefully
/// (exit 0, `serve_sigterm_shuts_down_gracefully` in `signals-process.json`), and
/// no process of the OCR child may outlive it.
fn serve_case(label: &str, name: &str) {
    const SERVER_TOKEN: &str = "serve-local-worker-token-0123456789abcdef";
    let sandbox = Sandbox::new(label);
    let probe = Probe::new(&sandbox.root);
    let bin = probe.install(&sandbox.root);
    let vault = sandbox.root.join("vault");
    let port = free_port();
    let listen = format!("127.0.0.1:{port}");
    let mut child = cli_command(
        &sandbox,
        &bin,
        &[
            "--vault",
            vault.to_str().expect("utf-8 vault"),
            "serve",
            "--listen",
            &listen,
            "--token",
            SERVER_TOKEN,
            "--local-worker",
            "--worker-engine",
            "tesseract",
        ],
    )
    .stderr(Stdio::piped())
    .spawn()
    .expect("start symdesk serve");
    // Wait for serve's own LISTENING line rather than for any listener on the
    // port: `free_port` releases the port before serve binds it, so a probe
    // connection can reach another process that took it meanwhile, and a serve
    // that exited early must fail the test with its own stderr.
    let stderr = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    {
        let mut pipe = child.stderr.take().expect("serve stderr");
        let stderr = std::sync::Arc::clone(&stderr);
        thread::spawn(move || {
            let mut chunk = [0_u8; 4096];
            while let Ok(read) = pipe.read(&mut chunk) {
                if read == 0 {
                    break;
                }
                stderr
                    .lock()
                    .expect("stderr buffer")
                    .push_str(&String::from_utf8_lossy(&chunk[..read]));
            }
        });
    }
    let seen = |stderr: &std::sync::Mutex<String>| stderr.lock().expect("stderr buffer").clone();
    let ready = format!("LISTENING http://{listen}");
    let until = Instant::now() + START_LIMIT;
    while !seen(&stderr).contains(&ready) {
        if let Some(status) = child.try_wait().expect("poll symdesk serve") {
            panic!(
                "serve exited before it listened ({status:?}): {}",
                seen(&stderr)
            );
        }
        assert!(
            Instant::now() < until,
            "serve did not listen: {}",
            seen(&stderr)
        );
        thread::sleep(Duration::from_millis(50));
    }
    if let Err(problem) = upload(port, SERVER_TOKEN) {
        let _ = child.kill();
        let _ = child.wait();
        panic!("{problem}; serve stderr: {}", seen(&stderr));
    }

    // The local worker polls every 5 seconds: the job is leased at the next poll.
    let (wrapper, sleep) = probe.wait_started();
    let _cleanup = GroupCleanup(Some(wrapper));
    signal(&child, name);
    // Recorded: graceful shutdown with exit status 0, not death by the signal.
    let until = Instant::now() + EXIT_LIMIT;
    let status = loop {
        if let Some(status) = child.try_wait().expect("poll symdesk") {
            break status;
        }
        if Instant::now() >= until {
            let _ = child.kill();
            let _ = child.wait();
            panic!("serve did not exit {EXIT_LIMIT:?} after the signal");
        }
        thread::sleep(Duration::from_millis(50));
    };
    assert_eq!(
        (status.code(), status.signal()),
        (Some(0), None),
        "{status:?}"
    );
    // The check is made at once and not after a grace period: the process is gone,
    // so a child that is still there is an orphan nothing will stop.
    let left = survivors(wrapper, sleep);
    assert_eq!(
        left,
        Vec::<String>::new(),
        "an OCR child process outlived symdesk serve"
    );
}

#[test]
fn serve_local_worker_sigint_stops_the_ocr_children() {
    serve_case("shutdown-serve-int", "INT");
}

#[test]
fn serve_local_worker_sigterm_stops_the_ocr_children() {
    serve_case("shutdown-serve-term", "TERM");
}
