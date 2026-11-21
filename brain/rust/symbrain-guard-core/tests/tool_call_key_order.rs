//! Canary: tool-call payloads serialise with sorted keys, whatever `preserve_order` says.

use serde_json::{Map, Value};
use symbrain_guard_core::ToolCall;

#[test]
fn args_and_result_are_serialised_sorted() {
    let mut args = Map::new();
    args.insert("path".to_owned(), Value::from("/tmp/x"));
    args.insert("recursive".to_owned(), Value::from(true));
    args.insert("add".to_owned(), Value::from(1));
    let mut result = Map::new();
    result.insert("z".to_owned(), Value::from(1));
    result.insert("a".to_owned(), Value::from(2));
    let call = ToolCall {
        server: "s".to_owned(),
        tool: "t".to_owned(),
        args: Some(Value::Object(args)),
        result: Some(Value::Object(result)),
        ..ToolCall::default()
    };
    let text = serde_json::to_string(&call).unwrap();
    assert!(
        text.contains(r#""args":{"add":1,"path":"/tmp/x","recursive":true}"#),
        "{text}"
    );
    assert!(text.contains(r#""result":{"a":2,"z":1}"#), "{text}");
}
