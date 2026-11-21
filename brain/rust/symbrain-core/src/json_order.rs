//! Key-order-independent JSON serialisation of `serde_json::Value`.
//!
//! Without `serde_json/preserve_order` a `Map` is a `BTreeMap` and serialises
//! sorted, which is what Go's `encoding/json` does for `map[string]any`. With
//! the feature (enabled by the Desktop workspace) it is an `IndexMap` and keeps
//! insertion order. [`SortedValue`] makes the serialisation boundary explicit:
//! object keys are written in byte order at every depth in both modes, so the
//! output bytes never depend on the feature.
//!
//! Use it where a `Value` is *built or parsed* and Go would have emitted a
//! sorted map. Do not use it for raw pass-through (`RawValue`, bytes copied from
//! a child process or a user file): those keep their source order in both modes.

use std::collections::BTreeMap;

use serde::ser::{Serialize, SerializeMap, SerializeSeq, Serializer};
use serde_json::{Map, Value};

/// Borrowed view of a `Value` that serialises every object with sorted keys.
#[derive(Debug, Clone, Copy)]
pub struct SortedValue<'a>(pub &'a Value);

impl Serialize for SortedValue<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self.0 {
            Value::Object(values) => {
                let mut entries: Vec<(&String, &Value)> = values.iter().collect();
                entries.sort_unstable_by(|left, right| left.0.cmp(right.0));
                let mut map = serializer.serialize_map(Some(entries.len()))?;
                for (key, value) in entries {
                    map.serialize_entry(key, &SortedValue(value))?;
                }
                map.end()
            }
            Value::Array(values) => {
                let mut sequence = serializer.serialize_seq(Some(values.len()))?;
                for value in values {
                    sequence.serialize_element(&SortedValue(value))?;
                }
                sequence.end()
            }
            value => value.serialize(serializer),
        }
    }
}

/// Borrowed view of a `serde_json::Map` that serialises with sorted keys at every depth.
#[derive(Debug, Clone, Copy)]
pub struct SortedMap<'a>(pub &'a Map<String, Value>);

impl Serialize for SortedMap<'_> {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut entries: Vec<(&String, &Value)> = self.0.iter().collect();
        entries.sort_unstable_by(|left, right| left.0.cmp(right.0));
        let mut map = serializer.serialize_map(Some(entries.len()))?;
        for (key, value) in entries {
            map.serialize_entry(key, &SortedValue(value))?;
        }
        map.end()
    }
}

/// `#[serde(serialize_with = "...")]` for a `Map<String, Value>` field.
///
/// # Errors
/// Returns the serializer's error.
pub fn serialize_sorted_map<S: Serializer>(
    value: &Map<String, Value>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    SortedMap(value).serialize(serializer)
}

/// `#[serde(serialize_with = "...")]` for a `BTreeMap<String, Value>` field
/// (also valid with `#[serde(flatten)]`): keys are already sorted, nested objects are not.
///
/// # Errors
/// Returns the serializer's error.
pub fn serialize_sorted_btree<S: Serializer>(
    value: &BTreeMap<String, Value>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.collect_map(value.iter().map(|(key, value)| (key, SortedValue(value))))
}

/// `#[serde(serialize_with = "...")]` for a `Value` field.
///
/// # Errors
/// Returns the serializer's error.
pub fn serialize_sorted<S: Serializer>(value: &Value, serializer: S) -> Result<S::Ok, S::Error> {
    SortedValue(value).serialize(serializer)
}

/// `#[serde(serialize_with = "...")]` for an `Option<Value>` field.
///
/// # Errors
/// Returns the serializer's error.
// serde's `serialize_with` requires exactly this `&Option<T>` signature.
#[allow(clippy::ref_option)]
pub fn serialize_sorted_option<S: Serializer>(
    value: &Option<Value>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    match value {
        Some(value) => serializer.serialize_some(&SortedValue(value)),
        None => serializer.serialize_none(),
    }
}

/// Compact JSON of a metadata map with sorted object keys at every depth.
///
/// # Errors
/// Returns a serialisation error.
pub fn map_to_string_sorted(map: &Map<String, Value>) -> Result<String, serde_json::Error> {
    serde_json::to_string(&SortedMap(map))
}

/// Compact JSON of `value` with sorted object keys at every depth.
///
/// # Errors
/// Returns a serialisation error (for example a non-finite number).
pub fn to_string_sorted(value: &Value) -> Result<String, serde_json::Error> {
    serde_json::to_string(&SortedValue(value))
}

/// Pretty JSON (two-space indent) of `value` with sorted object keys at every depth.
///
/// # Errors
/// Returns a serialisation error.
pub fn to_string_pretty_sorted(value: &Value) -> Result<String, serde_json::Error> {
    serde_json::to_string_pretty(&SortedValue(value))
}

/// Rebuilds `value` with sorted keys at every depth, for APIs that need an owned `Value`.
///
/// With `preserve_order` the rebuilt maps keep the sorted insertion order; without it
/// this is the identity.
#[must_use]
pub fn sorted(value: Value) -> Value {
    match value {
        Value::Object(values) => {
            let mut entries: Vec<(String, Value)> = values.into_iter().collect();
            entries.sort_unstable_by(|left, right| left.0.cmp(&right.0));
            Value::Object(
                entries
                    .into_iter()
                    .map(|(key, value)| (key, sorted(value)))
                    .collect(),
            )
        }
        Value::Array(values) => Value::Array(values.into_iter().map(sorted).collect()),
        value => value,
    }
}

#[cfg(test)]
#[path = "json_order_tests.rs"]
mod tests;
