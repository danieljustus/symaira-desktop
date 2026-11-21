//! Canaries: the bytes the broker sends to a child and hands back from a child do not depend on
//! `serde_json/preserve_order` (Go marshalled `map[string]any` with sorted keys). With the feature
//! on, a `Value` keeps insertion order, so both paths need an explicit sort.

#![cfg(feature = "test-fakemcp")]

use std::time::Duration;

use serde_json::value::RawValue;
use symbrain_broker::{Config, ManagedServer};

fn config(environment: &[(&str, &str)]) -> Config {
    let mut environment: Vec<_> = environment
        .iter()
        .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
        .collect();
    // The test child's explicit environment, not broker inheritance.
    if let Ok(profile) = std::env::var("LLVM_PROFILE_FILE") {
        environment.push(("LLVM_PROFILE_FILE".to_owned(), profile));
    }
    Config {
        name: "key-order".to_string(),
        binary_path: env!("CARGO_BIN_EXE_symbrain-fakemcp").to_string(),
        init_timeout: Duration::from_secs(5),
        max_restarts: 1,
        backoff_base: Duration::from_millis(10),
        shutdown_timeout: Duration::from_millis(500),
        env: Some(environment),
        ..Config::default()
    }
}

/// Request path: the child echoes the `arguments` it parsed from the request line; with the
/// feature on those keep the order the broker wrote them in.
#[test]
fn request_arguments_are_written_with_sorted_keys() {
    let server = ManagedServer::new(config(&[]));
    let arguments = RawValue::from_string(
        r#"{"zeta":1,"alpha":{"y":2,"b":1},"mid":[{"q":1,"c":2}]}"#.to_string(),
    )
    .expect("raw arguments");
    let result = server
        .call_tool("echo", Some(arguments.as_ref()))
        .expect("call echo");
    server.shutdown();
    assert_eq!(
        result.content[0].text,
        r#"{"alpha":{"b":1,"y":2},"mid":[{"c":2,"q":1}],"zeta":1}"#
    );
}

/// Result path: the child replies in `Value` order (`FAKEMCP_RAW_REPLY`); the broker re-encodes the
/// reply with sorted keys.
#[test]
fn child_reply_is_reencoded_with_sorted_keys() {
    let tools =
        r#"[{"name":"t","description":"d","input_schema":{"zeta":1,"alpha":{"y":2,"b":1}}}]"#;
    let server = ManagedServer::new(config(&[
        ("FAKEMCP_TOOLS", tools),
        ("FAKEMCP_RAW_REPLY", "1"),
    ]));
    let listed = server.list_tools().expect("list tools");
    server.shutdown();
    let schema = listed[0].input_schema.as_ref().expect("input schema");
    assert_eq!(schema.get(), r#"{"alpha":{"b":1,"y":2},"zeta":1}"#);
}
