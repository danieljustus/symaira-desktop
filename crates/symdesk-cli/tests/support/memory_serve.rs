//! Process harness shared by `serve_memory.rs` and `memory_serve_differential.rs`:
//! isolated roots, a started `symdesk serve`, a raw HTTP client and the memory
//! JWT helper.
#![allow(dead_code)]
#[path = "../../../test-support/process_env.rs"]
mod process_env;
use process_env::IsolatedEnvironment;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
use sha2::{Digest, Sha256};
use std::{
    io::{BufRead, BufReader, Read, Write},
    net::TcpStream,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

/// The memory owner's JWT signing secret (read from `JWT_SECRET_KEY`).
pub const SECRET: &str = "p8-memory-secret-0123456789abcdef0123";
pub const ADMIN: &str = "admin-token-0123456789abcdef0123456789abcdef";
pub const WORKER: &str = "worker-token-0123456789abcdef0123456789abcdef";
pub const SEED_DB: &str =
    "../../brain/rust/symbrain-cli/tests/fixtures/memory_native/memory_serve_oracle/seed.db";

/// The memory routes of `symbrain_memory::http` and the public one.
pub const MEMORY_ROUTES: [&str; 13] = [
    "/api/status",
    "/api/stats",
    "/api/search",
    "/api/set",
    "/api/list",
    "/api/sync/changes",
    "/api/sync/apply",
    "/api/sync/relay",
    "/api/get",
    "/api/delete",
    "/api/rules",
    "/api/entities",
    "/api/token/revoke",
];

pub fn hmac(key: &[u8], message: &[u8]) -> [u8; 32] {
    let mut block = [0_u8; 64];
    block[..key.len()].copy_from_slice(key);
    let mut inner = Sha256::new();
    inner.update(block.map(|b| b ^ 0x36));
    inner.update(message);
    let mut outer = Sha256::new();
    outer.update(block.map(|b| b ^ 0x5c));
    outer.update(inner.finalize());
    outer.finalize().into()
}

/// A memory JWT as `symbrain memory serve` accepts it.
pub fn jwt(secret: &str, sub: &str) -> String {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload = URL_SAFE_NO_PAD.encode(format!(
        r#"{{"jti":"jti-{sub}","iss":"symaira-memory","sub":"{sub}","iat":{now},"exp":{}}}"#,
        now + 3600
    ));
    let signature = URL_SAFE_NO_PAD.encode(hmac(
        secret.as_bytes(),
        format!("{header}.{payload}").as_bytes(),
    ));
    format!("{header}.{payload}.{signature}")
}

pub fn scratch(label: &str) -> PathBuf {
    static NEXT: AtomicUsize = AtomicUsize::new(0);
    let root = std::env::temp_dir().join(format!(
        "symdesk-serve-memory-{label}-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let _ = std::fs::remove_dir_all(&root);
    for sub in ["home", "cfg", "data", "cache", "vault"] {
        std::fs::create_dir_all(root.join(sub)).unwrap();
    }
    root
}

/// `symdesk` with an isolated environment under `root`.
pub fn command(root: &Path, args: &[&str]) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_symdesk"));
    command
        .isolated_env()
        .env("HOME", root.join("home"))
        .env("XDG_CONFIG_HOME", root.join("cfg"))
        .env("XDG_DATA_HOME", root.join("data"))
        .env("XDG_CACHE_HOME", root.join("cache"))
        .env("PATH", "/usr/bin:/bin")
        .env("TZ", "UTC")
        .env("JWT_SECRET_KEY", SECRET)
        // A refused loopback endpoint selects the deterministic hash embedding
        // (never a real Ollama on the host).
        .env("SYMMEMORY_OLLAMA_URL", "http://127.0.0.1:1/api/embeddings")
        .current_dir(root)
        .args(args);
    command
}

pub fn memory_db(root: &Path) -> PathBuf {
    root.join("data/symbrain/memory/default.db")
}

pub fn jwt_secret_file(root: &Path) -> PathBuf {
    root.join("cfg/symbrain/memory/jwt.secret")
}

/// The seeded database every enabled run starts from: profiles `reader` (read)
/// and `writer` (readwrite), copied from Brain's recorded oracle seed.
pub fn install_seed(root: &Path) {
    let target = memory_db(root);
    std::fs::create_dir_all(target.parent().unwrap()).unwrap();
    let seed = Path::new(env!("CARGO_MANIFEST_DIR")).join(SEED_DB);
    std::fs::copy(seed, target).unwrap();
}

pub struct Running {
    pub child: Child,
    pub port: u16,
    /// Everything the server wrote to stderr so far (its request log).
    pub log: Arc<Mutex<String>>,
    drain: Option<std::thread::JoinHandle<()>>,
}

impl Running {
    pub fn start(root: &Path, args: &[&str], envs: &[(&str, &str)]) -> Self {
        let vault = root.join("vault");
        let mut all = vec![
            "serve",
            "--vault",
            vault.to_str().unwrap(),
            "--token",
            ADMIN,
            "--worker-token",
            WORKER,
        ];
        if !args.iter().any(|arg| arg.starts_with("--listen")) {
            all.extend(["--listen", "127.0.0.1:0"]);
        }
        all.extend_from_slice(args);
        let mut command = command(root, &all);
        for (key, value) in envs {
            if value.is_empty() {
                command.env_remove(key);
            } else {
                command.env(key, value);
            }
        }
        let mut child = command
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let mut log = BufReader::new(child.stderr.take().unwrap());
        let mut line = String::new();
        let port = loop {
            line.clear();
            let read = log.read_line(&mut line).unwrap();
            assert!(read > 0, "server exited early: {:?}", child.try_wait());
            if let Some(address) = line.trim().strip_prefix("LISTENING http://") {
                break address.rsplit(':').next().unwrap().parse().unwrap();
            }
        };
        // Keep draining so a chatty server never blocks on a full pipe; the text
        // stays available to the test.
        let captured = Arc::new(Mutex::new(String::new()));
        let sink = Arc::clone(&captured);
        let drain = std::thread::spawn(move || {
            let mut line = String::new();
            while log.read_line(&mut line).is_ok_and(|read| read > 0) {
                sink.lock().unwrap().push_str(&line);
                line.clear();
            }
        });
        Self {
            child,
            port,
            log: captured,
            drain: Some(drain),
        }
    }

    /// SIGTERM, then the exit code.
    pub fn terminate(mut self) -> Option<i32> {
        let status = Command::new("/bin/kill")
            .args(["-TERM", &self.child.id().to_string()])
            .status()
            .unwrap();
        assert!(status.success());
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(status) = self.child.try_wait().unwrap() {
                return status.code();
            }
            assert!(Instant::now() < deadline, "server ignored SIGTERM");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// [`Running::terminate`], and everything the server logged to stderr.
    pub fn terminate_with_log(mut self) -> (Option<i32>, String) {
        let log = Arc::clone(&self.log);
        let drain = self.drain.take();
        let code = self.terminate();
        if let Some(drain) = drain {
            drain.join().unwrap();
        }
        let text = log.lock().unwrap().clone();
        (code, text)
    }

    pub fn request(
        &self,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: Option<&str>,
    ) -> Reply {
        request(self.port, method, target, headers, body)
    }

    pub fn bearer(&self, method: &str, target: &str, token: &str) -> Reply {
        let header = format!("Bearer {token}");
        let body = (method == "POST" || method == "PUT").then_some("{}");
        self.request(method, target, &[("Authorization", &header)], body)
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub struct Reply {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body: String,
}

impl Reply {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }
}

pub fn dechunk(mut body: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    while let Some(end) = body.windows(2).position(|w| w == b"\r\n") {
        let size = usize::from_str_radix(
            std::str::from_utf8(&body[..end])
                .unwrap()
                .split(';')
                .next()
                .unwrap()
                .trim(),
            16,
        )
        .unwrap_or(0);
        body = &body[end + 2..];
        if size == 0 || body.len() < size {
            break;
        }
        out.extend_from_slice(&body[..size]);
        body = &body[(size + 2).min(body.len())..];
    }
    out
}

/// One request, `Connection: close`, read to EOF.
pub fn request(
    port: u16,
    method: &str,
    target: &str,
    headers: &[(&str, &str)],
    body: Option<&str>,
) -> Reply {
    let mut text = format!("{method} {target} HTTP/1.1\r\n");
    if !headers.iter().any(|(k, _)| k.eq_ignore_ascii_case("host")) {
        text.push_str(&format!("Host: 127.0.0.1:{port}\r\n"));
    }
    for (key, value) in headers {
        text.push_str(&format!("{key}: {value}\r\n"));
    }
    if let Some(body) = body {
        text.push_str(&format!(
            "Content-Type: application/json\r\nContent-Length: {}\r\n",
            body.len()
        ));
    }
    text.push_str("Connection: close\r\n\r\n");
    if let Some(body) = body {
        text.push_str(body);
    }
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    stream.write_all(text.as_bytes()).unwrap();
    let mut wire = Vec::new();
    let _ = stream.read_to_end(&mut wire);
    let split = wire
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .unwrap_or_else(|| panic!("no response head for {method} {target}: {wire:?}"));
    let head = String::from_utf8_lossy(&wire[..split]).into_owned();
    let mut lines = head.split("\r\n");
    let status = lines
        .next()
        .unwrap()
        .split(' ')
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    let headers: Vec<(String, String)> = lines
        .filter_map(|line| line.split_once(':'))
        .map(|(k, v)| (k.to_ascii_lowercase(), v.trim().to_owned()))
        .collect();
    let chunked = headers
        .iter()
        .any(|(k, v)| k == "transfer-encoding" && v.contains("chunked"));
    let raw = &wire[split + 4..];
    let body = if chunked { dechunk(raw) } else { raw.to_vec() };
    Reply {
        status,
        headers,
        body: String::from_utf8_lossy(&body).into_owned(),
    }
}

/// The memory owner's refusal of a bearer that is not one of its JWTs.
pub const MEMORY_REFUSAL: &str = r#"{"code":"FORBIDDEN","error":"invalid or expired token"}"#;

pub fn memory_refusal(reply: &Reply, what: &str) {
    assert_eq!(reply.status, 401, "{what}: {} {}", reply.status, reply.body);
    assert_eq!(reply.body.trim(), MEMORY_REFUSAL, "{what}");
    assert!(
        reply.header("www-authenticate").is_none(),
        "{what}: Desktop's authenticator must not have answered"
    );
}

/// Desktop's refusal of a bearer that is not one of its tokens.
pub fn desktop_refusal(reply: &Reply, what: &str) {
    assert_eq!(reply.status, 401, "{what}: {} {}", reply.status, reply.body);
    assert!(
        reply.body.contains("authentication required"),
        "{what}: {}",
        reply.body
    );
    assert_eq!(reply.header("www-authenticate"), Some("Bearer"), "{what}");
}

/// A named, non-admin Desktop user created through the CLI; returns its token.
pub fn named_user(root: &Path) -> String {
    let output = command(
        root,
        &[
            "--vault",
            root.join("vault").to_str().unwrap(),
            "--json",
            "perm",
            "user",
            "add",
            "alice",
        ],
    )
    .output()
    .unwrap();
    assert!(
        output.status.success(),
        "perm user add: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let text = String::from_utf8(output.stdout).unwrap();
    let json: serde_json::Value = serde_json::from_str(text.trim()).unwrap();
    json["token"].as_str().expect("token").to_owned()
}

pub const DESKTOP_ROUTES: &[(&str, &str)] = &[
    ("GET", "/api/v1/status"),
    ("GET", "/api/v1/snapshot"),
    ("GET", "/api/v1/files?path=a.md"),
    ("PUT", "/api/v1/files?path=a.md"),
    ("GET", "/api/v1/jobs"),
    ("POST", "/api/v1/jobs/retry"),
    ("POST", "/api/v1/command"),
    ("POST", "/api/v1/ai/ask"),
    ("POST", "/api/v1/ai/transform"),
    ("POST", "/api/v1/ingest"),
    ("GET", "/api/v1/notebooks"),
    ("GET", "/api/v1/notebooks/x"),
    ("GET", "/api/v1/shares"),
    ("POST", "/api/v1/share"),
    ("DELETE", "/api/v1/share/x"),
    ("GET", "/api/v1/worker/input"),
    ("POST", "/api/v1/worker/lease"),
    ("POST", "/api/v1/worker/complete"),
    ("POST", "/api/v1/worker/fail"),
];

impl Reply {
    pub fn headers_without_date(&self) -> Vec<(String, String)> {
        self.headers
            .iter()
            .filter(|(key, _)| key != "date")
            .cloned()
            .collect()
    }
}

fn newest_source(dir: &Path) -> SystemTime {
    let mut newest = SystemTime::UNIX_EPOCH;
    let Ok(entries) = std::fs::read_dir(dir) else {
        return newest;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let candidate = if path.is_dir() {
            newest_source(&path)
        } else if path.extension().is_some_and(|ext| ext == "rs") {
            entry
                .metadata()
                .and_then(|m| m.modified())
                .unwrap_or(newest)
        } else {
            newest
        };
        newest = newest.max(candidate);
    }
    newest
}

/// `symbrain`, built from the current Brain sources: `target/<profile>/symbrain`
/// next to the test's `symdesk` (the joined workspace builds both); it is
/// rebuilt first when missing or older than the Brain sources.
pub fn symbrain() -> PathBuf {
    let desktop = PathBuf::from(env!("CARGO_BIN_EXE_symdesk"));
    let directory = desktop.parent().expect("target profile directory");
    let binary = directory.join("symbrain");
    let repository = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let sources = ["symbrain-memory", "symbrain-cli", "symbrain-core"]
        .map(|name| newest_source(&repository.join("brain/rust").join(name).join("src")));
    let stale = binary
        .metadata()
        .and_then(|m| m.modified())
        .map_or(true, |built| sources.iter().any(|source| *source > built));
    if stale {
        let release = directory.file_name().is_some_and(|name| name == "release");
        let mut build = Command::new(env!("CARGO"));
        build.args([
            "build",
            "--locked",
            "-p",
            "symbrain-cli",
            "--bin",
            "symbrain",
        ]);
        if release {
            build.arg("--release");
        }
        let status = build
            .current_dir(&repository)
            .status()
            .expect("cargo build");
        assert!(status.success(), "building symbrain failed");
    }
    assert!(binary.exists(), "{} was not built", binary.display());
    binary
}
