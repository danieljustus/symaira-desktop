use serde_json::{Map, Value, json};

use super::{
    SortedMap, SortedValue, map_to_string_sorted, serialize_sorted_btree, serialize_sorted_map,
    serialize_sorted_option, sorted, to_string_pretty_sorted, to_string_sorted,
};

/// Builds `{"zeta":..,"alpha":..,"nested":{"b":..,"a":..},"list":[{"y":..,"x":..}]}`
/// by inserting keys in non-alphabetical order, whatever `Map` is backed by.
fn unsorted() -> Value {
    let mut inner = Map::new();
    inner.insert("b".to_owned(), json!(2));
    inner.insert("a".to_owned(), json!(1));
    let mut item = Map::new();
    item.insert("y".to_owned(), json!("why"));
    item.insert("x".to_owned(), json!("ex"));
    let mut root = Map::new();
    root.insert("zeta".to_owned(), json!(true));
    root.insert("alpha".to_owned(), Value::Null);
    root.insert("nested".to_owned(), Value::Object(inner));
    root.insert("list".to_owned(), Value::Array(vec![Value::Object(item)]));
    Value::Object(root)
}

const SORTED: &str =
    r#"{"alpha":null,"list":[{"x":"ex","y":"why"}],"nested":{"a":1,"b":2},"zeta":true}"#;

#[test]
fn sorted_serialisation_is_alphabetical_at_every_depth() {
    assert_eq!(to_string_sorted(&unsorted()).unwrap(), SORTED);
    assert_eq!(
        serde_json::to_string(&SortedValue(&unsorted())).unwrap(),
        SORTED
    );
}

#[test]
fn pretty_sorted_serialisation_is_alphabetical() {
    let pretty = to_string_pretty_sorted(&unsorted()).unwrap();
    let reparsed: Value = serde_json::from_str(&pretty).unwrap();
    assert_eq!(to_string_sorted(&reparsed).unwrap(), SORTED);
    assert!(pretty.find("\"alpha\"").unwrap() < pretty.find("\"zeta\"").unwrap());
    assert!(pretty.find("\"x\"").unwrap() < pretty.find("\"y\"").unwrap());
}

#[test]
fn sorted_value_rebuild_serialises_alphabetically() {
    assert_eq!(serde_json::to_string(&sorted(unsorted())).unwrap(), SORTED);
}

#[test]
fn sorted_serialisation_keeps_scalar_bytes() {
    let value = json!({"b": 1.5, "a": [1, "two", null], "c": "<&>"});
    assert_eq!(
        to_string_sorted(&value).unwrap(),
        r#"{"a":[1,"two",null],"b":1.5,"c":"<&>"}"#
    );
}

#[test]
fn sorted_map_and_serde_with_helpers_sort_at_every_depth() {
    #[derive(serde::Serialize)]
    struct Holder {
        #[serde(serialize_with = "serialize_sorted_map")]
        map: Map<String, Value>,
        #[serde(serialize_with = "serialize_sorted_option")]
        optional: Option<Value>,
        #[serde(flatten, serialize_with = "serialize_sorted_btree")]
        extra: std::collections::BTreeMap<String, Value>,
    }
    let Value::Object(root) = unsorted() else {
        unreachable!("object")
    };
    assert_eq!(map_to_string_sorted(&root).unwrap(), SORTED);
    assert_eq!(serde_json::to_string(&SortedMap(&root)).unwrap(), SORTED);

    let holder = Holder {
        map: root.clone(),
        optional: Some(unsorted()),
        extra: std::collections::BTreeMap::from([("zz".to_owned(), unsorted())]),
    };
    assert_eq!(
        serde_json::to_string(&holder).unwrap(),
        format!(r#"{{"map":{SORTED},"optional":{SORTED},"zz":{SORTED}}}"#)
    );
}
