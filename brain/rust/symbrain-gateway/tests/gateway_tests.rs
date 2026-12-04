use std::collections::BTreeMap;
use std::fs;
use std::io::{self, Cursor, Read};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Value, json};
use symbrain_broker::{CallToolResult, Config, ContentBlock, ManagedServer, Tool};
use symbrain_gateway::{BackendError, Gateway, GatewayBackend, GatewayError};
use symbrain_mcp::{Request, Server, ServerError};
use symbrain_policy::profile::parse::parse;

const FIXTURE: &str = include_str!("fixtures/gateway_cases.json");

#[derive(Debug, Deserialize)]
struct Fixture {
    schema_version: u32,
    profile_toml: String,
    child_tools: Vec<FixtureTool>,
    cases: Vec<Case>,
    cancellation: CancellationCase,
}

#[derive(Debug, Deserialize)]
struct FixtureTool {
    name: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    input_schema: Option<Box<RawValue>>,
    #[serde(default)]
    annotations: Option<Value>,
}

#[derive(Debug, Deserialize)]
struct Case {
    id: String,
    #[serde(default)]
    child_behavior: Option<BTreeMap<String, String>>,
    requests: Vec<Value>,
    stdout: String,
    stdout_only_jsonrpc: bool,
    stdout_non_protocol_bytes: usize,
    #[serde(default)]
    error_classifications: Vec<ErrorClassification>,
}

#[derive(Debug, Deserialize)]
struct CancellationCase {
    request: Value,
    child_call_started: bool,
    connection_cancelled: bool,
    stdout: String,
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
struct ErrorClassification {
    request_id: i64,
    category: String,
    retryable: bool,
}

struct FixtureBackend {
    tools: Vec<Tool>,
    behavior: BTreeMap<String, String>,
    calls: Mutex<Vec<(String, Option<String>)>>,
}

struct CancellationReader {
    input: Cursor<Vec<u8>>,
    finish: Receiver<()>,
}

static NEXT_TEST_DIR: AtomicU64 = AtomicU64::new(0);

struct TestTempDir(PathBuf);

impl TestTempDir {
    fn new() -> Self {
        let unique = NEXT_TEST_DIR.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!(
            "symbrain-gateway-cancel-{}-{unique}",
            std::process::id()
        ));
        fs::create_dir(&path).expect("create cancellation fixture temp directory");
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TestTempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Locate the broker crate's test-only MCP child (`symbrain-fakemcp`, feature
/// `test-fakemcp`). It implements the same `FAKEMCP_*` contract as the Go
/// `internal/broker/testdata/fakemcp` child the oracle recorded the
/// cancellation transcript with, so the replay needs no Go toolchain. When the
/// workspace run did not leave the binary next to the test executable (a
/// `-p symbrain-gateway` run), produce it once into the same target directory.
fn rust_fake_mcp() -> PathBuf {
    let name = format!("symbrain-fakemcp{}", std::env::consts::EXE_SUFFIX);
    let executable = std::env::current_exe().expect("test executable path");
    // Cargo sets CARGO_TARGET_TMPDIR (`<target>/tmp`) for every integration test; its
    // parent is the target root with the classic layout (`<profile>/deps/`) and with
    // the build-dir layout of Rust 1.100 (`<profile>/build/<pkg>/<hash>/...`). Final
    // artifacts stay in `<target>/<profile>/`. (CACHEDIR.TAG is no marker: Cargo only
    // writes it into a target directory it creates itself, not a pre-created CI cache.)
    let target_dir = Path::new(env!("CARGO_TARGET_TMPDIR"))
        .parent()
        .expect("cargo target directory");
    let profile_dir = executable
        .ancestors()
        .find(|dir| dir.parent() == Some(target_dir))
        .expect("cargo profile directory")
        .to_path_buf();
    let candidate = profile_dir.join(&name);
    if candidate.is_file() {
        return candidate;
    }
    let mut command = Command::new(option_env!("CARGO").unwrap_or("cargo"));
    command
        .args([
            "build",
            "--locked",
            "-p",
            "symbrain-broker",
            "--features",
            "test-fakemcp",
            "--bin",
            "symbrain-fakemcp",
            "--target-dir",
        ])
        .arg(target_dir)
        .current_dir(env!("CARGO_MANIFEST_DIR"));
    if profile_dir
        .file_name()
        .is_some_and(|profile| profile == "release")
    {
        command.arg("--release");
    }
    let output = command.output().expect("run cargo for the fake MCP child");
    assert!(
        output.status.success(),
        "produce Rust fake MCP child failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(
        candidate.is_file(),
        "fake MCP child missing at {}",
        candidate.display()
    );
    candidate
}

fn cancellation_child_env(marker: &Path) -> Vec<(String, String)> {
    #[allow(unused_mut)] // Windows adds process environment needed by the child.
    let mut env = vec![
        (
            "FAKEMCP_TOOLS".to_string(),
            r#"[{"name":"health","description":"slow cancellation probe","behavior":"slow"}]"#
                .to_string(),
        ),
        ("FAKEMCP_SLOW_MS".to_string(), "5000".to_string()),
        (
            "FAKEMCP_CALL_MARKER".to_string(),
            marker.to_string_lossy().into_owned(),
        ),
    ];
    env
}

impl Read for CancellationReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let count = self.input.read(buffer)?;
        if count > 0 {
            return Ok(count);
        }
        self.finish
            .recv()
            .map_err(|error| io::Error::other(error.to_string()))?;
        Ok(0)
    }
}

impl GatewayBackend for FixtureBackend {
    fn list_tools(&self) -> Result<Vec<Tool>, BackendError> {
        Ok(self.tools.clone())
    }

    fn call_tool(
        &self,
        name: &str,
        arguments: Option<&RawValue>,
    ) -> Result<CallToolResult, BackendError> {
        self.calls.lock().expect("calls lock").push((
            name.to_string(),
            arguments.map(|value| value.get().to_string()),
        ));
        if self
            .behavior
            .get(name)
            .is_some_and(|value| value == "toolerror")
        {
            return Ok(CallToolResult {
                content: vec![ContentBlock {
                    kind: "text".to_string(),
                    text: format!("toolerror: intentional failure for {name}"),
                }],
                is_error: true,
            });
        }
        Ok(CallToolResult {
            content: vec![ContentBlock {
                kind: "text".to_string(),
                text: arguments.map_or_else(|| "{}".to_string(), |value| value.get().to_string()),
            }],
            is_error: false,
        })
    }
}

fn backend(fixture: &Fixture, behavior: Option<&BTreeMap<String, String>>) -> Arc<FixtureBackend> {
    let tools = fixture
        .child_tools
        .iter()
        .map(|tool| Tool {
            name: tool.name.clone(),
            description: tool.description.clone(),
            input_schema: tool.input_schema.as_ref().and_then(|schema| {
                // Go re-encoded the child's schema through `map[string]any` (sorted keys); sort
                // explicitly so the fixture does not depend on `serde_json/preserve_order`.
                serde_json::from_str::<Value>(schema.get())
                    .ok()
                    .and_then(|value| {
                        RawValue::from_string(
                            symbrain_core::json_order::to_string_sorted(&value).ok()?,
                        )
                        .ok()
                    })
            }),
            annotations: tool.annotations.clone(),
        })
        .collect();
    Arc::new(FixtureBackend {
        tools,
        behavior: behavior.cloned().unwrap_or_default(),
        calls: Mutex::new(Vec::new()),
    })
}

fn gateway(fixture: &Fixture, behavior: Option<&BTreeMap<String, String>>) -> Gateway {
    let profile = parse("gateway-fixture", &fixture.profile_toml).expect("fixture profile");
    let backend = backend(fixture, behavior);
    let backend: Arc<dyn GatewayBackend> = backend;
    Gateway::new(
        profile,
        BTreeMap::from([("vault".to_string(), backend)]),
        "dev",
    )
    .expect("gateway assembly")
}

fn render(gateway: &Gateway, requests: &[Value]) -> String {
    let mut input = Vec::new();
    for request in requests {
        serde_json::to_writer(&mut input, request).expect("request JSON");
        input.push(b'\n');
    }
    let mut output = Vec::new();
    Server::new(gateway)
        .serve_io(input.as_slice(), &mut output)
        .expect("dispatch");
    String::from_utf8(output).expect("UTF-8 response stream")
}

fn normalize_runtime_output(output: String) -> String {
    let marker = r#"\"generated_at\":\""#;
    let Some(start) = output.find(marker) else {
        return output;
    };
    let value_start = start + marker.len();
    let Some(relative_end) = output[value_start..].find(r#"\""#) else {
        return output;
    };
    let value_end = value_start + relative_end;
    format!(
        "{}<runtime>{}",
        &output[..value_start],
        &output[value_end..]
    )
}

fn error_classifications(output: &str) -> Vec<ErrorClassification> {
    output
        .lines()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter_map(|response| {
            let request_id = response.get("id")?.as_i64()?;
            let tool_error = response
                .pointer("/result/isError")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if tool_error {
                Some(ErrorClassification {
                    request_id,
                    category: "tool".to_string(),
                    retryable: false,
                })
            } else if response.get("error").is_some() {
                Some(ErrorClassification {
                    request_id,
                    category: "rpc".to_string(),
                    retryable: false,
                })
            } else {
                None
            }
        })
        .collect()
}

#[test]
fn fixture_is_the_complete_gateway_black_box_contract() {
    let fixture: Fixture = serde_json::from_str(FIXTURE).expect("gateway fixture");
    assert_eq!(fixture.schema_version, 1);
    assert_eq!(fixture.cases.len(), 8);

    for case in &fixture.cases {
        let gateway = gateway(&fixture, case.child_behavior.as_ref());
        let stdout = normalize_runtime_output(render(&gateway, &case.requests));
        assert_eq!(stdout, case.stdout, "fixture case {}", case.id);
        assert_eq!(
            error_classifications(&stdout),
            case.error_classifications,
            "fixture classifications {}",
            case.id
        );
        assert!(case.stdout_only_jsonrpc);
        assert_eq!(case.stdout_non_protocol_bytes, 0);
        for line in stdout.lines() {
            let value: Value = serde_json::from_str(line).expect("JSON-RPC line");
            assert_eq!(
                value.get("jsonrpc"),
                Some(&Value::String("2.0".to_string()))
            );
        }
    }
}

#[test]
fn in_flight_tools_call_cancellation_matches_go_oracle() {
    let fixture: Fixture = serde_json::from_str(FIXTURE).expect("gateway fixture");
    assert!(fixture.cancellation.child_call_started);
    assert!(fixture.cancellation.connection_cancelled);

    let temp = TestTempDir::new();
    let fake_mcp = rust_fake_mcp();
    let marker = temp.path().join("child-call-started");
    let managed = Arc::new(ManagedServer::new(Config {
        name: "vault".to_string(),
        binary_path: fake_mcp.to_string_lossy().into_owned(),
        init_timeout: Duration::from_secs(2),
        call_timeout: Duration::from_secs(10),
        shutdown_timeout: Duration::from_millis(25),
        env: Some(cancellation_child_env(&marker)),
        ..Config::default()
    }));
    let backend: Arc<dyn GatewayBackend> = managed.clone();
    let profile = parse("gateway-fixture", &fixture.profile_toml).expect("fixture profile");
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([("vault".to_string(), backend)]),
        "dev",
    )
    .expect("gateway assembly");
    let mut input = serde_json::to_vec(&fixture.cancellation.request).expect("request JSON");
    input.push(b'\n');
    let (finish_tx, finish_rx) = mpsc::channel();
    let reader = CancellationReader {
        input: Cursor::new(input),
        finish: finish_rx,
    };
    let cancelled = Arc::new(AtomicBool::new(false));
    let worker_cancelled = Arc::clone(&cancelled);
    let worker = std::thread::spawn(move || {
        let server = Server::new(gateway);
        let mut output = Vec::new();
        let result = server.serve_io_with_cancel(worker_cancelled.as_ref(), reader, &mut output);
        (result, output)
    });

    let deadline = Instant::now() + Duration::from_secs(3);
    while !fs::read_to_string(&marker).is_ok_and(|calls| calls.lines().any(|call| call == "health"))
        && Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(5));
    }
    let child_started =
        fs::read_to_string(&marker).is_ok_and(|calls| calls.lines().any(|call| call == "health"));
    if !child_started {
        cancelled.store(true, Ordering::Release);
        let _ = finish_tx.send(());
        let _ = worker.join();
        managed.shutdown();
        panic!("gateway never dispatched the in-flight call to the fake MCP child");
    }
    cancelled.store(true, Ordering::Release);
    finish_tx
        .send(())
        .expect("release reader after cancellation");

    let (result, output) = worker.join().expect("join MCP serve loop");
    managed.shutdown();
    assert!(matches!(result, Err(ServerError::Cancelled)));
    assert_eq!(
        String::from_utf8(output).expect("UTF-8 response stream"),
        fixture.cancellation.stdout
    );
}

#[test]
fn memory_identity_injection_is_caller_wins() {
    let profile = parse(
        "p",
        "[profile]\nname=\"p\"\n[servers.memory]\nenabled=true\nmode=\"read_write\"\n",
    )
    .expect("profile");
    let backend = Arc::new(FixtureBackend {
        tools: vec![Tool {
            name: "memory_search".to_string(),
            description: String::new(),
            input_schema: None,
            annotations: None,
        }],
        behavior: BTreeMap::new(),
        calls: Mutex::new(Vec::new()),
    });
    let calls = Arc::clone(&backend);
    let backend: Arc<dyn GatewayBackend> = backend;
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([("memory".to_string(), backend)]),
        "dev",
    )
    .expect("gateway");
    let request: Request = serde_json::from_value(json!({
        "jsonrpc":"2.0", "id":1, "method":"tools/call",
        "params":{"name":"memory_search","arguments":{"client_id":"caller"}}
    }))
    .expect("request");
    gateway.handle(&request).expect("dispatch");
    let recorded = calls.calls.lock().expect("calls lock");
    assert_eq!(recorded[0].1.as_deref(), Some(r#"{"client_id":"caller"}"#));
}

#[test]
fn identity_injection_covers_missing_unmapped_and_disabled_calls() {
    let profile = parse(
        "p",
        "[profile]\nname=\"p\"\n[servers.memory]\nenabled=true\nmode=\"read_write\"\n",
    )
    .expect("profile");
    let empty = symbrain_gateway::inject_identity(&profile, "memory", None, true)
        .expect("inject")
        .expect("arguments");
    assert_eq!(empty.get(), r#"{"client_id":"p"}"#);

    let raw = RawValue::from_string(r#"{"x":1}"#.to_string()).expect("raw");
    assert_eq!(
        symbrain_gateway::inject_identity(&profile, "vault", Some(&raw), true)
            .expect("unmapped")
            .expect("arguments")
            .get(),
        raw.get()
    );
    assert_eq!(
        symbrain_gateway::inject_identity(&profile, "memory", Some(&raw), false)
            .expect("disabled")
            .expect("arguments")
            .get(),
        raw.get()
    );
}

#[test]
fn routing_joins_all_content_and_classifies_broker_failures() {
    let result = CallToolResult {
        content: vec![
            ContentBlock {
                kind: "text".to_string(),
                text: "one".to_string(),
            },
            ContentBlock {
                kind: "text".to_string(),
                text: "two".to_string(),
            },
        ],
        is_error: false,
    };
    assert_eq!(symbrain_gateway::joined_text(&result), "one\ntwo");
    let timeout = GatewayError::Backend {
        server: "memory".to_string(),
        source: BackendError::Timeout {
            op: "tools/call".to_string(),
        },
    };
    assert_eq!(timeout.classification().category, "timeout");
    assert!(timeout.classification().retryable);
    let closed = GatewayError::Backend {
        server: "memory".to_string(),
        source: BackendError::Closed {
            op: "tools/call".to_string(),
            detail: "EOF".to_string(),
        },
    };
    assert_eq!(closed.classification().category, "closed");
    let rpc = GatewayError::Backend {
        server: "vault".to_string(),
        source: BackendError::Rpc {
            code: -32602,
            message: "invalid params".to_string(),
        },
    };
    assert_eq!(rpc.classification().category, "rpc");
    assert!(!rpc.classification().retryable);
}

#[test]
fn writer_loop_preserves_framed_gateway_responses() {
    let profile = parse(
        "p",
        "[profile]\nname=\"p\"\n[servers.vault]\nenabled=true\nmode=\"full\"\n",
    )
    .expect("profile");
    let gateway = Gateway::new(profile, BTreeMap::new(), "dev").expect("gateway");
    let body = r#"{"jsonrpc":"2.0","id":1,"method":"initialize"}"#;
    let input = format!("Content-Length: {}\r\n\r\n{body}", body.len());
    let mut output = Vec::new();
    Server::new(&gateway)
        .serve_io(input.as_bytes(), &mut output)
        .expect("serve");

    let output = String::from_utf8(output).expect("UTF-8 output");
    assert!(output.starts_with("Content-Length: "));
    let (header, response) = output.split_once("\r\n\r\n").expect("framed response");
    let length = header
        .strip_prefix("Content-Length: ")
        .expect("content length")
        .parse::<usize>()
        .expect("content length integer");
    assert_eq!(length, response.len());
    let value: Value = serde_json::from_str(response).expect("JSON-RPC response");
    assert_eq!(value["jsonrpc"], "2.0");
    assert_eq!(value["id"], 1);
}

#[test]
fn optional_modules_public_handlers_bound_tools_and_deny_unknown_calls() {
    let profile = parse(
        "optional",
        "[profile]\nname=\"optional\"\n\n[servers.operate]\nenabled=true\ntools_allow=[\"version\"]\n\n[servers.scope]\nenabled=true\ntools_allow=[\"scan\"]\n",
    )
    .expect("profile");
    let operate = Arc::new(FixtureBackend {
        tools: vec![
            Tool {
                name: "version".to_string(),
                description: String::new(),
                input_schema: None,
                annotations: None,
            },
            Tool {
                name: "not_allowlisted".to_string(),
                description: String::new(),
                input_schema: None,
                annotations: None,
            },
        ],
        behavior: BTreeMap::new(),
        calls: Mutex::new(Vec::new()),
    });
    let scope = Arc::new(FixtureBackend {
        tools: vec![
            Tool {
                name: "scan".to_string(),
                description: String::new(),
                input_schema: None,
                annotations: None,
            },
            Tool {
                name: "scope_not_allowlisted".to_string(),
                description: String::new(),
                input_schema: None,
                annotations: None,
            },
        ],
        behavior: BTreeMap::new(),
        calls: Mutex::new(Vec::new()),
    });
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([
            ("operate".to_string(), operate as Arc<dyn GatewayBackend>),
            ("scope".to_string(), scope as Arc<dyn GatewayBackend>),
        ]),
        "dev",
    )
    .expect("gateway");
    let names = gateway
        .tools()
        .into_iter()
        .map(|tool| tool.name)
        .collect::<Vec<_>>();
    assert!(names.iter().any(|name| name == "version"));
    assert!(names.iter().any(|name| name == "scan"));
    assert!(!names.iter().any(|name| name == "not_allowlisted"));
    assert!(!names.iter().any(|name| name == "scope_not_allowlisted"));

    for (id, name) in [(1, "version"), (2, "scan")] {
        let request: Request = serde_json::from_value(json!({
            "jsonrpc":"2.0", "id":id, "method":"tools/call",
            "params":{"name":name,"arguments":{}}
        }))
        .expect("request");
        let response = gateway.handle(&request).expect("call").expect("response");
        let value = serde_json::to_value(response).expect("response json");
        assert_eq!(value["result"]["isError"], false, "{name}: {value}");
    }

    let request: Request = serde_json::from_value(json!({
        "jsonrpc":"2.0", "id":3, "method":"tools/call",
        "params":{"name":"not_allowlisted","arguments":{}}
    }))
    .expect("request");
    let response = gateway.handle(&request).expect("call").expect("response");
    let value = serde_json::to_value(response).expect("response json");
    assert_eq!(value["error"]["code"], -32601);
}

#[test]
fn optional_modules_enabled_without_allowlist_remain_private() {
    let profile = parse(
        "default",
        "[profile]\nname=\"default\"\n\n[servers.operate]\nenabled=true\n",
    )
    .expect("profile");
    let operate = Arc::new(FixtureBackend {
        tools: vec![Tool {
            name: "version".to_string(),
            description: String::new(),
            input_schema: None,
            annotations: None,
        }],
        behavior: BTreeMap::new(),
        calls: Mutex::new(Vec::new()),
    });
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([("operate".to_string(), operate as Arc<dyn GatewayBackend>)]),
        "dev",
    )
    .expect("gateway");
    assert!(!gateway.tools().iter().any(|tool| tool.name == "version"));
}

#[test]
fn optional_modules_default_disabled_without_public_registration() {
    let profile = parse("default", "[profile]\nname=\"default\"\n").expect("profile");
    let operate = Arc::new(FixtureBackend {
        tools: vec![Tool {
            name: "version".to_string(),
            description: String::new(),
            input_schema: None,
            annotations: None,
        }],
        behavior: BTreeMap::new(),
        calls: Mutex::new(Vec::new()),
    });
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([("operate".to_string(), operate as Arc<dyn GatewayBackend>)]),
        "dev",
    )
    .expect("gateway");
    assert!(!gateway.tools().iter().any(|tool| tool.name == "version"));
}
