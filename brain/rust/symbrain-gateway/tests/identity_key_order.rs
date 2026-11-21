//! Identity injection re-encodes the caller's arguments; the bytes it forwards
//! must not depend on `serde_json`'s `preserve_order` feature (P5). Go decoded the
//! arguments into a `map[string]any` and marshalled them sorted, so the
//! feature-off (sorted) bytes are the contract.

use serde_json::value::RawValue;
use symbrain_policy::profile::parse::parse;

#[test]
fn injected_arguments_are_sorted_recursively_in_both_serde_json_modes() {
    let profile = parse(
        "p",
        "[profile]\nname=\"p\"\n[servers.memory]\nenabled=true\nmode=\"read_write\"\n",
    )
    .expect("profile");
    let raw = RawValue::from_string(r#"{"z":1,"a":{"y":[{"q":1,"b":2}],"b":3}}"#.to_string())
        .expect("raw");
    let injected = symbrain_gateway::inject_identity(&profile, "memory", Some(&raw), true)
        .expect("inject")
        .expect("arguments");
    assert_eq!(
        injected.get(),
        r#"{"a":{"b":3,"y":[{"b":2,"q":1}]},"client_id":"p","z":1}"#
    );
}
