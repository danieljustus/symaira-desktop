//! A handler panic must become a JSON-RPC internal error in the profile the
//! binary is built with (`make rust-release-panic-check` runs this with
//! `--release`). Joining Brain into the Desktop workspace dropped
//! `panic = "abort"` from the release profile (docs/one-core/plan.md D2); this
//! test fails if it comes back, because an aborting child dies before it can
//! answer the second request.
#![cfg(feature = "test-panicmcp")]

use std::io::Write;
use std::process::{Command, Stdio};

use serde_json::Value;

#[test]
fn handler_panics_are_contained_by_the_loop_in_this_profile() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_symbrain-panicmcp"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn panicmcp");
    let input = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"boom"}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/call"}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":3,"method":"strategy"}"#,
        "\n"
    );
    child
        .stdin
        .take()
        .expect("stdin")
        .write_all(input.as_bytes())
        .expect("write requests");
    let output = child.wait_with_output().expect("panicmcp output");
    assert!(
        output.status.success(),
        "panicmcp exited with {:?}",
        output.status
    );

    let mut responses: Vec<Value> = String::from_utf8(output.stdout)
        .expect("UTF-8")
        .lines()
        .map(|line| serde_json::from_str(line).expect("JSON-RPC response"))
        .collect();
    responses.sort_by_key(|response| response["id"].as_i64());
    assert_eq!(responses.len(), 3, "{responses:?}");
    for response in &responses[..2] {
        assert_eq!(response["error"]["code"], -32603, "{response}");
        assert_eq!(
            response["error"]["message"],
            "Internal error: handler panicked"
        );
    }
    assert_eq!(responses[2]["result"]["panic"], "unwind");
}
