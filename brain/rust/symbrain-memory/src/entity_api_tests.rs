//! Tests for the additive entity API (`entity_api.rs`).

use rusqlite::Connection;
use serde_json::json;

use crate::entity::stable_id;
use crate::{EntityRecord, GraphDelta, Store, StoreError};

fn count(store: &Store, sql: &str) -> i64 {
    let conn = store.lock().expect("lock");
    conn.query_row(sql, [], |row| row.get(0)).expect("count")
}

fn with_conn<T>(store: &Store, body: impl FnOnce(&Connection) -> T) -> T {
    body(&store.lock().expect("lock"))
}

/// An entity the way the CLI write path creates it (UUID id, type `other`).
fn link_cli(store: &Store, name: &str) -> String {
    with_conn(store, |conn| {
        crate::cli_entity::link_bytes(
            conn,
            true,
            "",
            "m-1",
            &[name.as_bytes().to_vec()],
            b"cli:symbrain",
        );
    });
    store
        .resolve_entity_id(name)
        .expect("resolve")
        .expect("created by link_bytes")
}

/// An entity the way a sync pull creates it, with the id the peer sent.
fn sync_entity(store: &Store, id: &str, name: &str) {
    let delta = GraphDelta {
        entities: vec![EntityRecord {
            id: id.to_owned(),
            name: name.to_owned(),
            kind: "person".to_owned(),
            aliases: json!([]),
            description: String::new(),
            created_by: "peer".to_owned(),
            created_at: "2026-01-01T00:00:00Z".to_owned(),
            updated_at: "2026-01-01T00:00:00Z".to_owned(),
        }],
        relations: Vec::new(),
    };
    store.client_apply_graph(&delta).expect("apply graph");
}

fn relation_ids(store: &Store) -> Vec<(String, String, String)> {
    with_conn(store, |conn| {
        let mut statement = conn
            .prepare("SELECT from_entity_id,to_entity_id,relation_type FROM entity_relations ORDER BY relation_type")
            .expect("prepare");
        statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
            .expect("query")
            .map(|row| row.expect("row"))
            .collect()
    })
}

fn assert_no_dangling_relations(store: &Store) {
    let dangling = count(
        store,
        "SELECT COUNT(*) FROM entity_relations r WHERE NOT EXISTS (SELECT 1 FROM entities e WHERE e.id=r.from_entity_id) OR NOT EXISTS (SELECT 1 FROM entities e WHERE e.id=r.to_entity_id)",
    );
    assert_eq!(
        dangling, 0,
        "every relation endpoint must be a stored entity"
    );
}

#[test]
fn entity_by_name_miss_and_blank_are_none() {
    let store = Store::open_in_memory().expect("store");
    assert_eq!(store.entity_by_name("Nobody").expect("lookup"), None);
    assert_eq!(store.entity_by_name("   ").expect("lookup"), None);
    assert_eq!(store.entity_by_name("").expect("lookup"), None);
}

#[test]
fn entity_by_name_returns_the_entities_row_case_insensitively() {
    let store = Store::open_in_memory().expect("store");
    let id = link_cli(&store, "Ada Lovelace");
    let row = store
        .entity_by_name("  ada LOVELACE ")
        .expect("lookup")
        .expect("found");
    assert_eq!(row["id"], id);
    assert_eq!(row["name"], "Ada Lovelace");
    assert_eq!(row["type"], "other");
    assert_eq!(row["created_by"], "cli:symbrain");
    // Same shape as Store::entities().
    assert_eq!(row, store.entities().expect("entities")[0]);
}

#[test]
fn entity_by_name_resolves_aliases() {
    let store = Store::open_in_memory().expect("store");
    let id = link_cli(&store, "Ada Lovelace");
    with_conn(&store, |conn| {
        conn.execute(
            "INSERT INTO entities_aliases(entity_id,alias) VALUES(?,?)",
            rusqlite::params![id, "Countess"],
        )
        .expect("alias");
    });
    let row = store
        .entity_by_name("countess")
        .expect("lookup")
        .expect("alias resolves");
    assert_eq!(row["id"], id);
    assert_eq!(row["name"], "Ada Lovelace");
}

#[test]
fn ensure_entity_creates_once_with_an_audit_row() {
    let store = Store::open_in_memory().expect("store");
    let first = store
        .ensure_entity(" Ann ", "person", "cli:symdesk")
        .expect("ensure");
    assert!(first.created);
    assert_eq!(first.entity["name"], "Ann");
    assert_eq!(first.entity["type"], "person");
    assert_eq!(first.entity["created_by"], "cli:symdesk");
    assert_eq!(first.entity["aliases"], json!([]));
    let id = first.entity["id"].as_str().expect("id").to_owned();
    assert_eq!(id.len(), 36, "UUID-shaped id like the CLI write path: {id}");
    assert!(!id.starts_with("memory-"), "never derived from the name");

    let (action, target_type, target_id, actor, detail): (String, String, String, String, String) =
        with_conn(&store, |conn| {
            conn.query_row(
                "SELECT action,target_type,target_id,actor,detail FROM audit_log",
                [],
                |row| {
                    Ok((
                        row.get(0)?,
                        row.get(1)?,
                        row.get(2)?,
                        row.get(3)?,
                        row.get(4)?,
                    ))
                },
            )
            .expect("exactly one audit row")
        });
    assert_eq!(
        (
            action.as_str(),
            target_type.as_str(),
            target_id.as_str(),
            actor.as_str()
        ),
        ("entity_create", "entity", id.as_str(), "cli:symdesk")
    );
    assert_eq!(detail, r#"{"name":"Ann","type":"person"}"#);

    // Second call: same entity, no insert, no second audit row, type untouched.
    let second = store
        .ensure_entity("ann", "organization", "cli:symdesk")
        .expect("ensure again");
    assert!(!second.created);
    assert_eq!(second.entity, first.entity);
    assert_eq!(count(&store, "SELECT COUNT(*) FROM entities"), 1);
    assert_eq!(count(&store, "SELECT COUNT(*) FROM audit_log"), 1);
}

#[test]
fn ensure_entity_audit_row_matches_the_link_bytes_shape() {
    let store = Store::open_in_memory().expect("store");
    link_cli(&store, "Linked");
    store
        .ensure_entity("Ensured", "other", "cli:symbrain")
        .expect("ensure");
    let rows: Vec<(String, String, String, String)> = with_conn(&store, |conn| {
        let mut statement = conn
            .prepare("SELECT action,target_type,actor,detail FROM audit_log ORDER BY detail")
            .expect("prepare");
        statement
            .query_map([], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .expect("query")
            .map(|row| row.expect("row"))
            .collect()
    });
    assert_eq!(
        rows,
        vec![
            (
                "entity_create".into(),
                "entity".into(),
                "cli:symbrain".into(),
                r#"{"name":"Ensured","type":"other"}"#.into()
            ),
            (
                "entity_create".into(),
                "entity".into(),
                "cli:symbrain".into(),
                r#"{"name":"Linked","type":"other"}"#.into()
            ),
        ]
    );
}

#[test]
fn ensure_entity_defaults_the_type_and_validates_the_name() {
    let store = Store::open_in_memory().expect("store");
    let ensured = store
        .ensure_entity("Standup", "  ", "cli:symdesk")
        .expect("ensure");
    assert_eq!(ensured.entity["type"], "other");
    assert!(matches!(
        store.ensure_entity("  ", "person", "cli:symdesk"),
        Err(StoreError::Invalid(message)) if message.contains("'name' is required")
    ));
}

#[test]
fn ensure_entity_resolves_an_alias_instead_of_creating() {
    let store = Store::open_in_memory().expect("store");
    let id = link_cli(&store, "Ada Lovelace");
    with_conn(&store, |conn| {
        conn.execute(
            "INSERT INTO entities_aliases(entity_id,alias) VALUES(?,?)",
            rusqlite::params![id, "Countess"],
        )
        .expect("alias");
    });
    let ensured = store
        .ensure_entity("Countess", "person", "cli:symdesk")
        .expect("ensure");
    assert!(!ensured.created);
    assert_eq!(ensured.entity["id"], id);
    assert_eq!(count(&store, "SELECT COUNT(*) FROM entities"), 1);
}

#[test]
fn ensure_entity_with_audit_disabled_writes_no_audit_row() {
    let store = Store::open_in_memory().expect("store");
    let ensured = store
        .ensure_entity_with_audit("Quiet", "person", "cli:symdesk", false)
        .expect("ensure");
    assert!(ensured.created);
    assert_eq!(count(&store, "SELECT COUNT(*) FROM audit_log"), 0);
}

#[test]
fn relate_named_on_cli_created_uuid_entities() {
    let store = Store::open_in_memory().expect("store");
    let ann = link_cli(&store, "Ann");
    let standup = link_cli(&store, "Standup");
    assert_ne!(
        ann,
        stable_id(&["entity", "ann"]),
        "premise: not the hash id"
    );

    let related = store
        .relate_named("ann", "attended", "STANDUP", "cli:symdesk")
        .expect("relate");
    assert_eq!(related["from_id"], ann);
    assert_eq!(related["to_id"], standup);
    assert_eq!(
        relation_ids(&store),
        vec![(ann, standup, "attended".to_owned())]
    );
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM entities"),
        2,
        "no shadow entities"
    );
    assert_no_dangling_relations(&store);
}

#[test]
fn legacy_relate_still_points_at_derived_ids_for_existing_names() {
    // Characterisation of the sealed MCP behaviour that relate_named avoids:
    // the INSERT OR IGNORE keeps the UUID entity, the relation uses the hash id.
    let store = Store::open_in_memory().expect("store");
    link_cli(&store, "Ann");
    link_cli(&store, "Standup");
    let outcome = store.relate("Ann", "Standup", "attended", "create");
    assert!(
        outcome.is_err(),
        "relate against UUID-id entities fails the foreign key: {outcome:?}"
    );
    assert!(relation_ids(&store).is_empty());
}

#[test]
fn relate_named_on_sync_created_entities() {
    let store = Store::open_in_memory().expect("store");
    // One peer id equals the derived hash id, one is an arbitrary peer id.
    let derived = stable_id(&["entity", "ann"]);
    sync_entity(&store, &derived, "Ann");
    sync_entity(&store, "peer-standup-42", "Standup");

    let related = store
        .relate_named("Ann", "attended", "Standup", "cli:symdesk")
        .expect("relate");
    assert_eq!(related["from_id"], derived);
    assert_eq!(related["to_id"], "peer-standup-42");
    assert_eq!(
        relation_ids(&store),
        vec![(derived, "peer-standup-42".to_owned(), "attended".to_owned())]
    );
    assert_eq!(count(&store, "SELECT COUNT(*) FROM entities"), 2);
    assert_no_dangling_relations(&store);
}

#[test]
fn relate_named_resolves_aliases() {
    let store = Store::open_in_memory().expect("store");
    let ada = link_cli(&store, "Ada Lovelace");
    let babbage = link_cli(&store, "Babbage");
    with_conn(&store, |conn| {
        conn.execute(
            "INSERT INTO entities_aliases(entity_id,alias) VALUES(?,?)",
            rusqlite::params![ada, "Countess"],
        )
        .expect("alias");
    });
    let related = store
        .relate_named("countess", "worked_with", "Babbage", "cli:symdesk")
        .expect("relate");
    assert_eq!(related["from_id"], ada);
    assert_eq!(related["to_id"], babbage);
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM entities"),
        2,
        "alias did not create an entity"
    );
    assert_eq!(
        relation_ids(&store),
        vec![(ada, babbage, "worked_with".to_owned())]
    );
}

#[test]
fn relate_named_creates_missing_endpoints_and_is_idempotent() {
    let store = Store::open_in_memory().expect("store");
    store
        .relate_named("Ann", "attended", "Standup", "cli:symdesk")
        .expect("relate");
    store
        .relate_named("Ann", "attended", "Standup", "cli:symdesk")
        .expect("repeat");
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM entities WHERE type='other'"),
        2
    );
    assert_eq!(count(&store, "SELECT COUNT(*) FROM entity_relations"), 1);
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM audit_log WHERE action='entity_create'"
        ),
        2,
        "one audit row per created endpoint, none for the repeat"
    );
    assert_eq!(
        count(
            &store,
            "SELECT COUNT(*) FROM entity_relations WHERE created_by='cli:symdesk'"
        ),
        1
    );
    assert_no_dangling_relations(&store);
}

#[test]
fn relate_named_rejects_blank_arguments() {
    let store = Store::open_in_memory().expect("store");
    for (from, relation, to, field) in [
        ("", "r", "b", "from"),
        ("a", " ", "b", "relation"),
        ("a", "r", "\t", "to"),
    ] {
        let error = store
            .relate_named(from, relation, to, "cli:symdesk")
            .expect_err("blank");
        assert!(
            matches!(&error, StoreError::Invalid(message) if message.contains(&format!("'{field}' is required"))),
            "{error}"
        );
    }
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM entities"),
        0,
        "validation precedes writes"
    );
}

#[test]
fn relate_named_is_atomic_when_the_relation_insert_fails() {
    let store = Store::open_in_memory().expect("store");
    with_conn(&store, |conn| {
        conn.execute_batch("DROP TABLE entity_relations")
            .expect("drop");
    });
    assert!(
        store
            .relate_named("Ann", "attended", "Standup", "cli:symdesk")
            .is_err()
    );
    assert_eq!(
        count(&store, "SELECT COUNT(*) FROM entities"),
        0,
        "endpoints roll back too"
    );
    assert_eq!(count(&store, "SELECT COUNT(*) FROM audit_log"), 0);
}
