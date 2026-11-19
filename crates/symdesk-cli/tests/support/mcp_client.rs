// A small line-mode MCP client for the tests that talk to a real `symdesk`
// process one request at a time (docs/rust-port/mcp-additions.md). Every
// stdout line must be one JSON-RPC frame: a stray byte fails the test.
#![allow(dead_code)]

use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    path::{Path, PathBuf},
    process::{Child, ChildStdin, Command, Stdio},
    sync::mpsc,
    thread,
    time::Duration,
};

use serde_json::{Value, json};

use crate::process_env::IsolatedEnvironment;

/// The Ed25519 seed the journal tests sign with (the identity name does not matter).
pub const IDENTITY_KEY: &str = "20c025ec2e2b7a02f9af66b4ac6515aa3d05663dc21b5b7117d2570bc72a47c9";
pub const SYMDESK: &str = env!("CARGO_BIN_EXE_symdesk");
const WAIT: Duration = Duration::from_secs(60);

/// A hermetic directory tree: HOME, XDG and TMPDIR below one fresh root.
pub struct Sandbox {
    pub root: PathBuf,
}

impl Sandbox {
    pub fn new(label: &str) -> Self {
        let root = std::env::temp_dir().join(format!(
            "symdesk-{label}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("clock")
                .as_nanos()
        ));
        for dir in ["home", "data", "config", "tmp", "vault", "cwd"] {
            fs::create_dir_all(root.join(dir)).expect("sandbox directory");
        }
        Self { root }
    }

    /// `symdesk <args>` with a hermetic environment and an empty PATH, so no
    /// sibling tool (`symdesk inspect`, `symvault`, `security`) is ever found.
    pub fn command(&self, args: &[&str]) -> Command {
        let mut command = Command::new(SYMDESK);
        command.args(args).isolated_env();
        for (name, dir) in [
            ("HOME", "home"),
            ("USERPROFILE", "home"),
            ("XDG_DATA_HOME", "data"),
            ("XDG_CONFIG_HOME", "config"),
            ("TMPDIR", "tmp"),
            ("TMP", "tmp"),
            ("TEMP", "tmp"),
        ] {
            command.env(name, self.root.join(dir));
        }
        command
            .env("PATH", "")
            .env("LANG", "C")
            .env("LC_ALL", "C")
            .env("TZ", "UTC")
            .current_dir(self.root.join("cwd"));
        command
    }

    /// `symdesk room init` with the test identity `x`.
    pub fn init_room(&self, room: &Path) {
        let output = self
            .command(&["room", "init", "--name", "T", "--identity", "x"])
            .arg(room)
            .env("SYMROOM_IDENTITY_KEY", IDENTITY_KEY)
            .output()
            .expect("run room init");
        assert!(
            output.status.success(),
            "room init: {}",
            String::from_utf8_lossy(&output.stderr)
        );
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

pub struct Session {
    child: Child,
    stdin: Option<ChildStdin>,
    lines: mpsc::Receiver<String>,
    stderr: mpsc::Receiver<Vec<u8>>,
    next_id: u64,
}

impl Session {
    pub fn start(mut command: Command) -> Self {
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("start the MCP server");
        let stdin = child.stdin.take();
        let stdout = child.stdout.take().expect("stdout pipe");
        let mut stderr = child.stderr.take().expect("stderr pipe");
        let (line_tx, lines) = mpsc::channel();
        thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            loop {
                let mut line = String::new();
                match reader.read_line(&mut line) {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {
                        if line_tx.send(line).is_err() {
                            break;
                        }
                    }
                }
            }
        });
        let (err_tx, stderr_rx) = mpsc::channel();
        thread::spawn(move || {
            let mut bytes = Vec::new();
            let _ = stderr.read_to_end(&mut bytes);
            let _ = err_tx.send(bytes);
        });
        Self {
            child,
            stdin,
            lines,
            stderr: stderr_rx,
            next_id: 1,
        }
    }

    /// Sends one request and returns the raw stdout line of its answer, which
    /// must be a JSON-RPC frame with the same id.
    pub fn raw_request(&mut self, method: &str, params: Value) -> String {
        let id = self.next_id;
        self.next_id += 1;
        let request = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        let stdin = self.stdin.as_mut().expect("stdin is open");
        writeln!(stdin, "{request}").expect("write the request");
        stdin.flush().expect("flush the request");
        let line = match self.lines.recv_timeout(WAIT) {
            Ok(line) => line,
            Err(error) => {
                let _ = self.child.kill();
                panic!("no answer to {request}: {error}");
            }
        };
        let frame: Value = serde_json::from_str(line.trim_end_matches('\n'))
            .unwrap_or_else(|error| panic!("stdout is not a JSON-RPC frame ({error}): {line:?}"));
        assert_eq!(frame["jsonrpc"], "2.0", "{line:?}");
        assert_eq!(frame["id"], id, "{line:?}");
        line
    }

    pub fn request(&mut self, method: &str, params: Value) -> Value {
        let line = self.raw_request(method, params);
        serde_json::from_str(&line).expect("frame")
    }

    pub fn call_raw(&mut self, name: &str, arguments: Value) -> String {
        self.raw_request("tools/call", json!({"name": name, "arguments": arguments}))
    }

    pub fn call(&mut self, name: &str, arguments: Value) -> Value {
        serde_json::from_str(&self.call_raw(name, arguments)).expect("frame")
    }

    /// `tools/list` as the names in order and the whole tool objects.
    pub fn tools(&mut self) -> Vec<Value> {
        let frame = self.request("tools/list", json!({}));
        frame["result"]["tools"]
            .as_array()
            .expect("tools array")
            .clone()
    }

    /// Closes stdin (clean EOF), then returns what is left on stdout, the stderr
    /// bytes and the exit code. Anything left on stdout is a protocol violation
    /// for the callers that asked for every answer already.
    pub fn finish(mut self) -> (String, Vec<u8>, Option<i32>) {
        drop(self.stdin.take());
        let status = self.child.wait().expect("wait for the server");
        let mut rest = String::new();
        while let Ok(line) = self.lines.recv_timeout(Duration::from_millis(200)) {
            rest.push_str(&line);
        }
        let stderr = self.stderr.recv_timeout(WAIT).unwrap_or_default();
        (rest, stderr, status.code())
    }
}

/// The text of a `tools/call` answer, with its `isError` flag.
pub fn tool_text(frame: &Value) -> (String, bool) {
    let result = &frame["result"];
    (
        result["content"][0]["text"]
            .as_str()
            .unwrap_or_else(|| panic!("not a tool result: {frame}"))
            .to_owned(),
        result["isError"].as_bool().expect("isError"),
    )
}

/// Every file below `dir` (relative path, bytes), for before/after comparisons.
pub fn snapshot(dir: &Path) -> std::collections::BTreeMap<String, Vec<u8>> {
    fn walk(base: &Path, dir: &Path, out: &mut std::collections::BTreeMap<String, Vec<u8>>) {
        for entry in fs::read_dir(dir).expect("read dir") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                walk(base, &path, out);
            } else {
                let name = path
                    .strip_prefix(base)
                    .expect("below base")
                    .to_string_lossy()
                    .into_owned();
                out.insert(name, fs::read(&path).expect("read file"));
            }
        }
    }
    let mut out = std::collections::BTreeMap::new();
    walk(dir, dir, &mut out);
    out
}

/// Recursive copy (the room journal is a plain directory tree).
pub fn copy_tree(from: &Path, to: &Path) {
    fs::create_dir_all(to).expect("create copy target");
    for entry in fs::read_dir(from).expect("read dir") {
        let entry = entry.expect("entry");
        let target = to.join(entry.file_name());
        if entry.path().is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            fs::copy(entry.path(), &target).expect("copy file");
        }
    }
}
