//! Canary: memory output is byte-identical with and without `serde_json/preserve_order`.

use serde_json::{Map, Value};
use symbrain_memory::Store;

fn unsorted_metadata() -> Map<String, Value> {
    let mut metadata = Map::new();
    metadata.insert("zeta".to_owned(), Value::String("z".to_owned()));
    metadata.insert("alpha".to_owned(), Value::String("a".to_owned()));
    metadata
}

#[test]
fn memory_serialises_metadata_sorted_whatever_the_insertion_order() {
    let store = Store::open_in_memory().unwrap();
    let memory = store
        .set("fact", "global", "reference", unsorted_metadata(), false)
        .unwrap();
    for memory in [memory.clone(), store.get(&memory.id).unwrap().unwrap()] {
        let text = serde_json::to_string(&memory).unwrap();
        assert!(
            text.contains(r#""metadata":{"alpha":"a","zeta":"z"}"#),
            "{text}"
        );
    }
}

#[test]
fn relate_and_graph_outputs_have_sorted_keys() {
    let store = Store::open_in_memory().unwrap();
    let created = store.relate("a", "b", "knows", "create").unwrap();
    assert_eq!(
        serde_json::to_string(&created).unwrap(),
        r#"{"action":"create","from":"a","relation":"knows","to":"b"}"#
    );
    let graph = serde_json::to_string(&store.graph_neighbors("a", 1).unwrap()).unwrap();
    assert!(
        graph.starts_with(r#"{"edges":[{"from":"a","from_entity_id":"#),
        "{graph}"
    );
    assert!(
        graph.contains(r#""nodes":[{"aliases":[],"created_at":"#),
        "{graph}"
    );
    let deleted = store.relate("a", "b", "knows", "delete").unwrap();
    assert_eq!(
        serde_json::to_string(&deleted).unwrap(),
        r#"{"action":"delete","deleted":true,"from":"a","relation":"knows","to":"b"}"#
    );
}

#[test]
fn entity_rows_have_sorted_keys() {
    let store = Store::open_in_memory().unwrap();
    store.relate("a", "b", "knows", "create").unwrap();
    let rows = serde_json::to_string(&store.entities().unwrap()).unwrap();
    assert!(
        rows.starts_with(r#"[{"aliases":[],"created_at":"#),
        "{rows}"
    );
}
