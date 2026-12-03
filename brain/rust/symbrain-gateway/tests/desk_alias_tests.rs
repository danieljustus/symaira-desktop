//! Gateway behaviour of the `desk` core alias with fake backends:
//! the vault+desk catalog (no collision, `desk_vault_health`), default-deny,
//! and the `desk_related` rule that follows the profile's memory setting.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use symbrain_broker::{CallToolResult, ContentBlock, Tool};
use symbrain_gateway::{BackendError, Gateway, GatewayBackend, GatewayResponse};
use symbrain_mcp::Request;
use symbrain_policy::profile::parse::parse;
use tempfile::TempDir;

#[derive(Default)]
struct FakeBackend {
    tools: Vec<&'static str>,
    calls: Mutex<Vec<String>>,
}

impl FakeBackend {
    fn new(tools: &[&'static str]) -> Arc<Self> {
        Arc::new(Self {
            tools: tools.to_vec(),
            calls: Mutex::new(Vec::new()),
        })
    }

    fn calls(&self) -> Vec<String> {
        self.calls.lock().expect("calls lock").clone()
    }
}

impl GatewayBackend for FakeBackend {
    fn list_tools(&self) -> Result<Vec<Tool>, BackendError> {
        Ok(self
            .tools
            .iter()
            .map(|name| Tool {
                name: (*name).to_string(),
                description: String::new(),
                input_schema: None,
                annotations: None,
            })
            .collect())
    }

    fn call_tool(
        &self,
        name: &str,
        _arguments: Option<&serde_json::value::RawValue>,
    ) -> Result<CallToolResult, BackendError> {
        self.calls
            .lock()
            .expect("calls lock")
            .push(name.to_string());
        Ok(CallToolResult {
            content: vec![ContentBlock {
                kind: "text".to_string(),
                text: format!("called {name}"),
            }],
            is_error: false,
        })
    }
}

struct Harness {
    gateway: Gateway,
    backends: BTreeMap<&'static str, Arc<FakeBackend>>,
    _memory_dir: TempDir,
}

fn harness(profile_toml: &str, children: &[(&'static str, &[&'static str])]) -> Harness {
    let profile = parse("desk-test", profile_toml).expect("profile parses");
    let memory_dir = TempDir::new().expect("temp dir");
    let mut servers: BTreeMap<String, Arc<dyn GatewayBackend>> = BTreeMap::new();
    let mut backends = BTreeMap::new();
    for (alias, tools) in children {
        let backend = FakeBackend::new(tools);
        backends.insert(*alias, Arc::clone(&backend));
        servers.insert((*alias).to_string(), backend as Arc<dyn GatewayBackend>);
    }
    let gateway = Gateway::with_memory_db(
        profile,
        servers,
        "test",
        Some(memory_dir.path().join("default.db")),
    )
    .expect("gateway assembles");
    Harness {
        gateway,
        backends,
        _memory_dir: memory_dir,
    }
}

fn listed_names(gateway: &Gateway) -> Vec<String> {
    gateway.tools().into_iter().map(|tool| tool.name).collect()
}

fn call(gateway: &Gateway, name: &str) -> Value {
    let request: Request = serde_json::from_value(json!({
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"name": name, "arguments": {}},
    }))
    .expect("request decodes");
    let response: Option<GatewayResponse> = gateway.handle(&request).expect("dispatch");
    serde_json::to_value(response.expect("a response")).expect("serializes")
}

const VAULT_HEALTH_CHILD: &[&str] = &["health", "get_entry"];
const DESK_CHILD: &[&str] = &["vault_health", "desk_status", "desk_ls", "desk_related"];

#[test]
fn vault_and_desk_both_enabled_start_and_keep_both_health_tools() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.vault]
enabled = true
mode = "full"

[servers.desk]
enabled = true
tools_allow = ["desk_vault_health", "desk_status"]
"#,
        &[("vault", VAULT_HEALTH_CHILD), ("desk", DESK_CHILD)],
    );
    let names = listed_names(&harness.gateway);
    assert!(names.contains(&"vault_health".to_string()), "{names:?}");
    assert!(
        names.contains(&"desk_vault_health".to_string()),
        "{names:?}"
    );
    assert!(names.contains(&"desk_status".to_string()), "{names:?}");
    assert!(
        !names.contains(&"desk_ls".to_string()),
        "non-allowlisted tool leaked: {names:?}"
    );
    assert_eq!(
        names
            .iter()
            .filter(|name| name.ends_with("vault_health"))
            .count(),
        2,
        "exactly the credential and the desk tool: {names:?}"
    );
    assert!(
        harness.gateway.degradations().is_empty(),
        "{:?}",
        harness.gateway.degradations()
    );
}

#[test]
fn calls_reach_the_owning_backend_under_its_original_name() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.vault]
enabled = true
mode = "full"

[servers.desk]
enabled = true
tools_allow = ["desk_vault_health", "desk_status"]
"#,
        &[("vault", VAULT_HEALTH_CHILD), ("desk", DESK_CHILD)],
    );
    let desk_reply = call(&harness.gateway, "desk_vault_health");
    assert!(
        desk_reply.to_string().contains("called vault_health"),
        "{desk_reply}"
    );
    let vault_reply = call(&harness.gateway, "vault_health");
    assert!(
        vault_reply.to_string().contains("called health"),
        "{vault_reply}"
    );
    assert_eq!(harness.backends["desk"].calls(), ["vault_health"]);
    assert_eq!(harness.backends["vault"].calls(), ["health"]);
}

#[test]
fn enabling_desk_without_an_allowlist_exposes_no_desk_tool() {
    let harness = harness(
        "[profile]\nname = \"desk-test\"\n\n[servers.desk]\nenabled = true\n",
        &[("desk", DESK_CHILD)],
    );
    let names = listed_names(&harness.gateway);
    for name in DESK_CHILD {
        assert!(
            !names.contains(&(*name).to_string()),
            "default-deny broken for {name}: {names:?}"
        );
    }
    let reply = call(&harness.gateway, "desk_status");
    assert!(reply.to_string().contains("Unknown tool"), "{reply}");
    assert_eq!(
        harness.backends["desk"].calls(),
        [] as [std::string::String; 0]
    );
}

#[test]
fn desk_related_is_hidden_when_memory_is_not_enabled() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.desk]
enabled = true
tools_allow = ["desk_related", "desk_status"]
"#,
        &[("desk", DESK_CHILD)],
    );
    let names = listed_names(&harness.gateway);
    assert!(names.contains(&"desk_status".to_string()));
    assert!(!names.contains(&"desk_related".to_string()), "{names:?}");
    let reply = call(&harness.gateway, "desk_related");
    assert!(
        reply.to_string().contains("Unknown tool"),
        "refused at call time: {reply}"
    );
    assert!(
        harness.backends["desk"].calls().is_empty(),
        "never forwarded"
    );
}

#[test]
fn desk_related_is_hidden_when_memory_denies_its_entity_tools() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.memory]
enabled = true
mode = "read_only"
tools_deny = ["entity_list"]

[servers.desk]
enabled = true
tools_allow = ["desk_related"]
"#,
        &[("desk", DESK_CHILD)],
    );
    let names = listed_names(&harness.gateway);
    assert!(!names.contains(&"desk_related".to_string()), "{names:?}");
    let reply = call(&harness.gateway, "desk_related");
    assert!(reply.to_string().contains("Unknown tool"), "{reply}");
    assert_eq!(
        harness.backends["desk"].calls(),
        [] as [std::string::String; 0]
    );
}

#[test]
fn desk_related_is_hidden_when_memory_allowlist_omits_graph_neighbors() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.memory]
enabled = true
mode = "read_only"
tools_allow = ["memory_search", "entity_list"]

[servers.desk]
enabled = true
tools_allow = ["desk_related"]
"#,
        &[("desk", DESK_CHILD)],
    );
    assert!(!listed_names(&harness.gateway).contains(&"desk_related".to_string()));
}

#[test]
fn desk_related_is_exposed_and_forwarded_when_memory_serves_entities() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.memory]
enabled = true
mode = "read_only"

[servers.desk]
enabled = true
tools_allow = ["desk_related"]
"#,
        &[("desk", DESK_CHILD)],
    );
    assert!(listed_names(&harness.gateway).contains(&"desk_related".to_string()));
    let reply = call(&harness.gateway, "desk_related");
    assert!(reply.to_string().contains("called desk_related"), "{reply}");
    assert_eq!(harness.backends["desk"].calls(), ["desk_related"]);
}

#[test]
fn desk_related_rule_does_not_touch_other_desk_tools() {
    let harness = harness(
        r#"
[profile]
name = "desk-test"

[servers.desk]
enabled = true
tools_allow = ["desk_status", "desk_ls"]
"#,
        &[("desk", DESK_CHILD)],
    );
    let names = listed_names(&harness.gateway);
    assert!(names.contains(&"desk_status".to_string()));
    assert!(names.contains(&"desk_ls".to_string()));
}
