//! Canary for the joined Cargo workspace (docs/one-core/plan.md P6, decision D1):
//! `serde_json/preserve_order` is enabled workspace-wide, so Brain crates are
//! built and tested with insertion-ordered maps. Brain's output must not depend
//! on it (docs/one-core/preserve-order-probe.md); this test exists so that
//! dropping the feature fails here first with one clear message instead of in
//! every fixture that would then see a different mode than the one it runs in.

use serde_json::json;

#[test]
fn workspace_builds_serde_json_with_preserve_order() {
    assert_eq!(
        serde_json::to_string(&json!({"b": 1, "a": 2})).expect("serialise"),
        r#"{"b":1,"a":2}"#,
        "serde_json lost `preserve_order`: re-enable it in the root [workspace.dependencies]"
    );
}
