//! Canary for the joined Cargo workspace (docs/one-core/plan.md P6, decision D1):
//! Desktop's frozen Go transcripts depend on `serde_json/preserve_order`
//! (insertion order, `json!` literals written in the Go output order). If the
//! feature is dropped from the root `[workspace.dependencies]`, this test fails
//! first with one clear message instead of ~55 transcripts.

use serde_json::json;

#[test]
fn workspace_builds_serde_json_with_preserve_order() {
    assert_eq!(
        serde_json::to_string(&json!({"b": 1, "a": 2})).expect("serialise"),
        r#"{"b":1,"a":2}"#,
        "serde_json lost `preserve_order`: re-enable it in the root [workspace.dependencies]"
    );
}
