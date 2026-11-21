//! Canary: JSON-RPC responses serialise `Value` payloads with sorted keys, whether or not
//! `serde_json/preserve_order` is enabled (Go emitted `map[string]any`, sorted).

use serde_json::{Map, Value};
use symbrain_mcp::{ErrorObject, Response};

/// Keys inserted in non-alphabetical order at every depth, whatever backs `Map`.
fn unsorted(tag: &str) -> Value {
    let mut inner = Map::new();
    inner.insert("b".to_owned(), Value::from(2));
    inner.insert("a".to_owned(), Value::from(1));
    let mut root = Map::new();
    root.insert("zeta".to_owned(), Value::from(tag));
    root.insert("alpha".to_owned(), Value::Array(vec![Value::Object(inner)]));
    Value::Object(root)
}

#[test]
fn success_response_sorts_id_and_result() {
    let response = Response::success(unsorted("id"), unsorted("result"));
    assert_eq!(
        serde_json::to_string(&response).unwrap(),
        r#"{"jsonrpc":"2.0","id":{"alpha":[{"a":1,"b":2}],"zeta":"id"},"result":{"alpha":[{"a":1,"b":2}],"zeta":"result"}}"#
    );
}

#[test]
fn error_response_sorts_error_data() {
    let mut response = Response::error(Value::from(7), -32603, "boom");
    response.error = Some(ErrorObject {
        code: -32603,
        message: "boom".to_owned(),
        data: Some(unsorted("data")),
    });
    assert_eq!(
        serde_json::to_string(&response).unwrap(),
        r#"{"jsonrpc":"2.0","id":7,"error":{"code":-32603,"message":"boom","data":{"alpha":[{"a":1,"b":2}],"zeta":"data"}}}"#
    );
}
