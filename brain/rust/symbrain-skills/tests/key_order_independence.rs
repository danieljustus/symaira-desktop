//! Canary: skill install markers write identical bytes with and without
//! `serde_json/preserve_order`; unknown additive fields keep sorted nested objects.

use std::path::Path;

use serde_json::{Map, Value};
use symbrain_skills::install::{encode_marker, new_marker};

#[test]
fn marker_extra_fields_are_sorted_at_every_depth() {
    let mut marker = new_marker("claude", "demo", Path::new("/render"), "hash", false);
    let mut inner = Map::new();
    inner.insert("y".to_owned(), Value::from(2));
    inner.insert("x".to_owned(), Value::from(1));
    marker
        .extra
        .insert("future_field".to_owned(), Value::Object(inner));
    let text = String::from_utf8(encode_marker(&marker).unwrap()).unwrap();
    let x = text.find("\"x\"").expect("x present");
    let y = text.find("\"y\"").expect("y present");
    assert!(x < y, "{text}");
}
