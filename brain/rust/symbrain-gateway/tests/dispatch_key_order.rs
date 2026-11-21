//! A routed `tools/call` re-encodes the caller's `arguments` in dispatch; the
//! bytes a backend receives must not depend on `serde_json`'s `preserve_order`
//! feature (P5). Go decoded the request into `map[string]any` and marshalled
//! the arguments sorted, so the feature-off (sorted) bytes are the contract for
//! every routing branch: an unmapped server, a caller-supplied `client_id`,
//! disabled identity injection and an injected identity.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use serde_json::value::RawValue;
use symbrain_broker::{CallToolResult, ContentBlock, Tool};
use symbrain_gateway::{BackendError, Gateway, GatewayBackend};
use symbrain_mcp::Request;
use symbrain_policy::profile::parse::parse;

struct Recorder {
    tool: &'static str,
    calls: Mutex<Vec<Option<String>>>,
}

impl GatewayBackend for Recorder {
    fn list_tools(&self) -> Result<Vec<Tool>, BackendError> {
        Ok(vec![Tool {
            name: self.tool.to_string(),
            description: String::new(),
            input_schema: None,
            annotations: None,
        }])
    }

    fn call_tool(
        &self,
        _name: &str,
        arguments: Option<&RawValue>,
    ) -> Result<CallToolResult, BackendError> {
        self.calls
            .lock()
            .expect("calls lock")
            .push(arguments.map(|value| value.get().to_string()));
        Ok(CallToolResult {
            content: vec![ContentBlock {
                kind: "text".to_string(),
                text: "ok".to_string(),
            }],
            is_error: false,
        })
    }
}

/// Sends one `tools/call` whose argument keys are reversed at every depth and
/// returns the argument bytes the backend received.
fn forwarded(
    profile_toml: &str,
    server: &str,
    child_tool: &'static str,
    exposed: &str,
    arguments: &str,
    injection: bool,
) -> String {
    let profile = parse("p", profile_toml).expect("profile");
    let recorder = Arc::new(Recorder {
        tool: child_tool,
        calls: Mutex::new(Vec::new()),
    });
    let backend: Arc<dyn GatewayBackend> = recorder.clone();
    let gateway = Gateway::new(
        profile,
        BTreeMap::from([(server.to_string(), backend)]),
        "dev",
    )
    .expect("gateway")
    .with_identity_injection(injection);
    let body = format!(
        r#"{{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{{"name":"{exposed}","arguments":{arguments}}}}}"#
    );
    let request: Request = serde_json::from_str(&body).expect("request");
    gateway.handle(&request).expect("dispatch");
    let calls = recorder.calls.lock().expect("calls lock");
    assert_eq!(calls.len(), 1, "one backend call for {exposed}");
    calls[0].clone().expect("arguments forwarded")
}

const MEMORY: &str = "[profile]\nname=\"p\"\n[servers.memory]\nenabled=true\nmode=\"read_write\"\n";
const VAULT: &str = "[profile]\nname=\"p\"\n[servers.vault]\nenabled=true\nmode=\"full\"\n";
const REVERSED: &str = r#"{"z":1,"a":{"y":[{"q":1,"b":2}],"b":3}}"#;
const SORTED: &str = r#"{"a":{"b":3,"y":[{"b":2,"q":1}]},"z":1}"#;

#[test]
fn an_unmapped_server_receives_sorted_arguments() {
    let got = forwarded(VAULT, "vault", "health", "vault_health", REVERSED, true);
    assert_eq!(got, SORTED);
}

#[test]
fn a_caller_supplied_client_id_is_forwarded_sorted() {
    let reversed = r#"{"z":1,"client_id":"caller","a":{"y":[{"q":1,"b":2}],"b":3}}"#;
    let got = forwarded(
        MEMORY,
        "memory",
        "memory_search",
        "memory_search",
        reversed,
        true,
    );
    assert_eq!(
        got,
        r#"{"a":{"b":3,"y":[{"b":2,"q":1}]},"client_id":"caller","z":1}"#
    );
}

#[test]
fn disabled_identity_injection_forwards_sorted_arguments() {
    let got = forwarded(
        MEMORY,
        "memory",
        "memory_search",
        "memory_search",
        REVERSED,
        false,
    );
    assert_eq!(got, SORTED);
}

#[test]
fn an_injected_identity_is_forwarded_sorted() {
    let got = forwarded(
        MEMORY,
        "memory",
        "memory_search",
        "memory_search",
        REVERSED,
        true,
    );
    assert_eq!(
        got,
        r#"{"a":{"b":3,"y":[{"b":2,"q":1}]},"client_id":"p","z":1}"#
    );
}
