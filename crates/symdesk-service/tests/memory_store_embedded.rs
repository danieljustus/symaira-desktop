//! Behaviour of the embedded memory store (plan P3, K1 design §5-§7): what the
//! Desktop writes and reads through `symbrain-memory`, against a temp database.
//! Feature-gated: it runs only with `--features symdesk-service/embedded-memory`.
#![cfg(all(unix, feature = "embedded-memory"))]

use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use rusqlite::{Connection, params};
use symbrain_memory::Store;
use symdesk_service::{
    memory_port::{MemoryPort, Provenance},
    memory_store::{self, EmbeddedPort},
};

const CHILD_DB: &str = "SYMDESK_EMBEDDED_TEST_CHILD_DB";
const CHILD_TAG: &str = "SYMDESK_EMBEDDED_TEST_CHILD_TAG";
// Brain's committed store (current schema); read-only here, copied before use.
const SEED_DB: &str = concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/../../brain/rust/symbrain-cli/tests/fixtures/memory_native/memory_native_set/plain-default.seed.db"
);

fn scratch(name: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "symdesk-embedded-{name}-{}-{nanos}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).expect("scratch dir");
    dir
}

fn provenance() -> Provenance<'static> {
    Provenance {
        source_ref: "meetings/2026-11-20-weekly.md",
    }
}

/// A store at a fresh path, opened the way Desktop opens it.
fn fresh(name: &str) -> (PathBuf, Arc<Store>) {
    let database = scratch(name).join("memory.db");
    let store = memory_store::open(&database).expect("open fresh store");
    (database, store)
}

/// Records a migration this build does not know, as a newer Brain would.
fn record_newer_migration(database: &Path) {
    let connection = Connection::open(database).expect("open for seeding");
    connection
        .execute(
            "INSERT INTO schema_migrations(version) VALUES ('035_future_schema')",
            [],
        )
        .expect("seed newer migration");
}

#[test]
fn set_redacts_credentials_before_the_store_keeps_them() {
    let (_database, store) = fresh("redact");
    let port = EmbeddedPort::new(store.clone());
    let secret = "sk_test_0123456789abcdefghijklmnop";
    let value = format!(
        "Deploy used api_key={secret} and pulled https://deploy:hunter2-very-secret@example.com/repo"
    );

    let record = port
        .set_memory(&value, "project", &[], provenance())
        .expect("set");

    assert!(!record.content.contains(secret), "{}", record.content);
    assert!(!record.content.contains("hunter2"), "{}", record.content);
    assert!(record.content.contains("[REDACTED]"), "{}", record.content);
    let stored = store.get(&record.id).expect("get").expect("stored row");
    assert!(!stored.content.contains(secret));
    assert!(!stored.content.contains("hunter2"));
    let metadata = serde_json::to_string(&stored.metadata).expect("metadata json");
    assert!(!metadata.contains(secret), "{metadata}");
    assert!(!metadata.contains("hunter2"), "{metadata}");
}

#[test]
fn set_records_provenance_metadata_and_the_fact_actor() {
    let (_database, store) = fresh("provenance");
    let port = EmbeddedPort::new(store.clone());

    let record = port
        .set_memory("Launch moved to May", "project", &[], provenance())
        .expect("set");

    let stored = store.get(&record.id).expect("get").expect("stored row");
    assert_eq!(stored.metadata["source"], "symdesk");
    assert_eq!(
        stored.metadata["source_ref"],
        "meetings/2026-11-20-weekly.md"
    );
    assert!(
        stored.metadata.get("fact_sha256").is_none(),
        "no hash of the fact is stored: {:?}",
        stored.metadata
    );
    assert_eq!(stored.created_by, "desk:meeting");
    assert_eq!(stored.kind, "project");
    assert_eq!(stored.scope, "project");
}

#[test]
fn set_links_named_entities_and_reports_their_ids() {
    let (_database, store) = fresh("links");
    let port = EmbeddedPort::new(store.clone());
    let ann = port.ensure_entity("Ann", "person").expect("ensure Ann");

    let record = port
        .set_memory(
            "Ann owns the vendor list",
            "project",
            &["Ann".to_owned(), "Meeting m-1".to_owned()],
            provenance(),
        )
        .expect("set");

    let ids = record.entities.expect("entity ids");
    assert!(ids.contains(&ann.id), "{ids:?} must contain {}", ann.id);
    assert_eq!(ids.len(), 2, "both named entities are linked: {ids:?}");
}

#[test]
fn ensure_is_idempotent_and_keeps_the_existing_type() {
    let (_database, store) = fresh("ensure");
    let port = EmbeddedPort::new(store);

    let first = port.ensure_entity("Dana Example", "person").expect("first");
    let second = port.ensure_entity("Dana Example", "other").expect("second");
    let by_case = port
        .ensure_entity("dana example", "other")
        .expect("by case");

    assert_eq!(second.id, first.id);
    assert_eq!(by_case.id, first.id);
    assert_eq!(second.kind, "person", "an existing type is not rewritten");
}

#[test]
fn relate_resolves_entities_created_under_each_id_scheme() {
    let (_database, store) = fresh("id-schemes");
    let port = EmbeddedPort::new(store.clone());
    // UUID from the CLI write path (ensure) ...
    port.ensure_entity("Uuid Person", "person")
        .expect("uuid entity");
    // ... and a stable-hash id from the MCP relate path (Store::relate). The
    // embedded relate must resolve both stored ids, not derive its own.
    store
        .relate("Stable Person", "Stable Other", "knows", "create")
        .expect("stable-id entities");

    port.relate_entities("Uuid Person", "attended", "Stable Person")
        .expect("relate across id schemes");

    let found = port.get_neighbors("Uuid Person").expect("neighbours");
    let names: Vec<String> = found
        .nodes
        .unwrap_or_default()
        .into_iter()
        .map(|node| node.name)
        .collect();
    assert_eq!(names, vec!["Stable Person".to_owned()]);
    let edges = found.edges.unwrap_or_default();
    assert_eq!(edges.len(), 1);
    assert_eq!(edges[0].relation_type, "attended");
}

#[test]
fn relate_creates_missing_endpoints_as_other() {
    let (_database, store) = fresh("missing-endpoints");
    let port = EmbeddedPort::new(store);

    port.relate_entities("Fresh Alpha", "knows", "Fresh Beta")
        .expect("relate with missing endpoints succeeds");

    let alpha = port.show_entity("Fresh Alpha").expect("alpha exists");
    let beta = port.show_entity("Fresh Beta").expect("beta exists");
    assert_eq!(alpha.kind, "other");
    assert_eq!(beta.kind, "other");
}

#[test]
fn neighbours_exclude_the_start_node_and_list_each_edge() {
    let (_database, store) = fresh("neighbours");
    let port = EmbeddedPort::new(store);
    port.relate_entities("Hub", "knows", "Spoke A")
        .expect("edge a");
    port.relate_entities("Spoke B", "knows", "Hub")
        .expect("edge b");

    let found = port.get_neighbors("Hub").expect("neighbours");

    let mut names: Vec<String> = found
        .nodes
        .unwrap_or_default()
        .into_iter()
        .map(|node| node.name)
        .collect();
    names.sort();
    assert_eq!(names, vec!["Spoke A".to_owned(), "Spoke B".to_owned()]);
    let edges = found.edges.unwrap_or_default();
    assert_eq!(edges.len(), 2);
    assert!(edges.iter().all(|edge| edge.relation_type == "knows"));
}

#[test]
fn neighbours_of_an_unknown_entity_are_an_error_like_the_process_adapter() {
    let (_database, store) = fresh("unknown-neighbours");
    let port = EmbeddedPort::new(store);
    let error = port
        .get_neighbors("Nobody Here")
        .expect_err("unknown entity");
    assert!(error.contains("Nobody Here"), "{error}");
}

/// Inserts an entity row without alias resolution (the store's own API resolves
/// an existing alias to its owner, so a same-named entity needs a raw row).
fn insert_entity(database: &Path, id: &str, name: &str) {
    let connection = Connection::open(database).expect("insert connection");
    connection
        .execute(
            "INSERT INTO entities(id,name,type,aliases,description,created_by,created_at,updated_at) VALUES(?1,?2,'person','[]','','test','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z')",
            params![id, name],
        )
        .expect("insert entity");
}

/// Gives the entity named `name` the alias `alias` in both places the store
/// keeps aliases (the JSON column and the rows that name resolution reads).
fn add_alias(database: &Path, name: &str, alias: &str) {
    let connection = Connection::open(database).expect("alias connection");
    let id: String = connection
        .query_row("SELECT id FROM entities WHERE name=?1", [name], |row| {
            row.get(0)
        })
        .expect("entity id");
    connection
        .execute(
            "UPDATE entities SET aliases=?1 WHERE id=?2",
            params![serde_json::json!([alias]).to_string(), id],
        )
        .expect("alias column");
    connection
        .execute(
            "INSERT INTO entities_aliases(entity_id,alias) VALUES(?1,?2)",
            params![id, alias],
        )
        .expect("alias row");
}

#[test]
fn neighbours_start_at_the_named_entity_even_when_an_alias_row_came_first() {
    // Babbage is created first and carries the alias "Ada Lovelace". The walk
    // must start at the entity named "Ada Lovelace" and report only her edges.
    let (database, store) = fresh("neighbours-alias-first");
    let port = EmbeddedPort::new(store);
    port.ensure_entity("Babbage", "person").expect("babbage");
    add_alias(&database, "Babbage", "Ada Lovelace");
    // `ensure_entity` resolves the alias to Babbage, so Ada is inserted directly.
    insert_entity(&database, "ada-lovelace", "Ada Lovelace");
    port.relate_entities("Ada Lovelace", "worked_with", "Countess")
        .expect("ada edge");
    port.relate_entities("Babbage", "knows", "Charles")
        .expect("babbage edge");
    let ada_id = port.show_entity("Ada Lovelace").expect("ada").id;

    let found = port.get_neighbors("Ada Lovelace").expect("neighbours");

    let names: Vec<String> = found
        .nodes
        .unwrap_or_default()
        .into_iter()
        .map(|node| node.name)
        .collect();
    assert_eq!(names, vec!["Countess".to_owned()]);
    let edges = found.edges.unwrap_or_default();
    assert_eq!(edges.len(), 1, "only Ada's edge");
    assert_eq!(edges[0].from_entity_id, ada_id);
    assert_eq!(edges[0].relation_type, "worked_with");
}

#[test]
fn reads_of_a_missing_database_are_empty_and_create_nothing() {
    let root = scratch("lazy-reads");
    let database = root.join("data").join("memory.db");
    let port = EmbeddedPort::at(database.clone());

    let listed = port.list_entities().expect("list");
    assert_eq!(listed.map(|rows| rows.len()), Some(0));
    assert!(port.get_neighbors("Nobody").is_err());
    assert!(port.show_entity("Nobody").is_err());
    assert!(
        port.resolve_candidates("Nobody")
            .expect("candidates")
            .is_none()
    );
    assert!(!database.exists(), "a read must not create the database");
    assert!(
        !root.join("data").exists(),
        "a read must not create its directory"
    );
}

#[test]
fn the_first_write_creates_the_database() {
    let root = scratch("lazy-write");
    let database = root.join("data").join("memory.db");
    let port = EmbeddedPort::at(database.clone());
    assert!(!database.exists());

    port.ensure_entity("Ann", "person").expect("first write");

    assert!(database.exists(), "the first write creates the database");
    assert_eq!(port.show_entity("Ann").expect("written").kind, "person");
}

#[test]
fn the_schema_probe_waits_for_a_lock_holder_within_the_busy_timeout() {
    let database = scratch("probe-busy").join("memory.db");
    drop(Store::open(&database).expect("create the database"));
    // Rollback-journal mode: a reader needs a SHARED lock, which an EXCLUSIVE
    // transaction refuses at once. (Under WAL, readers are not blocked by a
    // writer, so the rollback journal is what exercises the probe's own wait.)
    let holder = Connection::open(&database).expect("holder");
    let mode: String = holder
        .pragma_update_and_check(None, "journal_mode", "DELETE", |row| row.get(0))
        .expect("rollback journal mode");
    assert_eq!(
        mode.to_lowercase(),
        "delete",
        "the probe must meet a rollback-journal database"
    );
    holder
        .execute_batch("BEGIN EXCLUSIVE")
        .expect("take the exclusive lock");
    let release = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(1_000));
        drop(holder);
    });

    let started = Instant::now();
    let opened = memory_store::open_existing(&database);
    let waited = started.elapsed();
    release.join().expect("release thread");

    assert!(
        opened.is_ok(),
        "the probe must wait for the lock, not fail: {:?}",
        opened.err()
    );
    assert!(
        waited >= Duration::from_millis(800),
        "the probe waited {waited:?}"
    );
}

#[test]
fn symbrain_memory_alone_accepts_a_newer_schema_so_desktop_must_refuse() {
    // Documents the linked crate's current behaviour. If Brain starts refusing
    // a newer schema, flip this test and keep the Desktop pre-check as well.
    let (database, store) = fresh("crate-newer");
    drop(store);
    record_newer_migration(&database);

    let opened = Store::open(&database).is_ok();

    assert!(
        opened,
        "the crate opened a newer schema; Desktop refuses it before Store::open"
    );
}

#[test]
fn open_refuses_a_newer_schema_even_after_the_store_was_cached() {
    let (database, store) = fresh("cached-newer");
    drop(store);
    // This open populates the process-wide cache for `database`.
    let cached = memory_store::open(&database).expect("first open");
    drop(cached);
    record_newer_migration(&database);

    let error = memory_store::open(&database)
        .err()
        .expect("cache must not bypass the schema check");
    assert!(error.contains("newer symbrain"), "{error}");
    assert!(error.contains("035_future_schema"), "{error}");
}

#[test]
fn a_previous_schema_database_is_migrated_forward() {
    let root = scratch("previous-schema");
    let database = root.join("memory.db");
    fs::copy(SEED_DB, &database).expect("copy Brain seed database");
    // Simulate the previous release: its newest migration was never recorded.
    let newest = {
        let connection = Connection::open(&database).expect("open copy");
        let newest: String = connection
            .query_row(
                "SELECT version FROM schema_migrations ORDER BY version DESC LIMIT 1",
                [],
                |row| row.get(0),
            )
            .expect("newest version");
        connection
            .execute("DELETE FROM schema_migrations WHERE version=?1", [&newest])
            .expect("forget newest");
        newest
    };

    let store = memory_store::open(&database).expect("previous schema opens");

    let connection = Connection::open(&database).expect("reopen copy");
    let recorded: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM schema_migrations WHERE version=?1",
            [&newest],
            |row| row.get(0),
        )
        .expect("count");
    assert_eq!(
        recorded, 1,
        "{newest} is recorded again after the forward open"
    );
    drop(store);
}

#[test]
fn the_store_runs_in_wal_mode() {
    let (database, store) = fresh("wal");
    drop(store);
    let connection = Connection::open(&database).expect("inspect");
    let mode: String = connection
        .query_row("PRAGMA journal_mode", [], |row| row.get(0))
        .expect("journal mode");
    assert_eq!(mode.to_lowercase(), "wal");
}

#[test]
fn a_write_waits_for_a_concurrent_writer_within_the_busy_timeout() {
    let (database, store) = fresh("busy");
    let port = EmbeddedPort::new(store);
    let blocker = Connection::open(&database).expect("blocker");
    blocker
        .execute_batch("BEGIN IMMEDIATE")
        .expect("hold the writer lock");
    let release = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(1_000));
        blocker.execute_batch("COMMIT").expect("release the lock");
    });

    let started = Instant::now();
    let record = port
        .set_memory(
            "written while another writer holds the lock",
            "project",
            &[],
            provenance(),
        )
        .expect("the write waits instead of failing with SQLITE_BUSY");
    let waited = started.elapsed();
    release.join().expect("release thread");

    assert!(!record.id.is_empty());
    assert!(
        waited >= Duration::from_millis(800),
        "the write must have waited for the lock, waited {waited:?}"
    );
    assert!(
        waited < Duration::from_secs(5),
        "bounded by the 5 s busy timeout"
    );
}

/// Child process body for [`two_processes_write_one_database_without_busy_errors`].
/// Does nothing unless the parent set the environment.
#[test]
fn child_writer() {
    let Ok(database) = std::env::var(CHILD_DB) else {
        return;
    };
    let tag = std::env::var(CHILD_TAG).expect("child tag");
    let store = memory_store::open(Path::new(&database)).expect("child open");
    let port = EmbeddedPort::new(store);
    for index in 0..150 {
        port.set_memory(
            &format!("child {tag} fact {index}"),
            "project",
            &[],
            provenance(),
        )
        .unwrap_or_else(|error| panic!("child {tag} write {index}: {error}"));
    }
}

#[test]
fn two_processes_write_one_database_without_busy_errors() {
    let (database, store) = fresh("two-processes");
    drop(store);
    let exe = std::env::current_exe().expect("test binary");
    let children: Vec<_> = ["a", "b"]
        .into_iter()
        .map(|tag| {
            std::process::Command::new(&exe)
                .args(["child_writer", "--exact", "--nocapture", "--test-threads=1"])
                .env(CHILD_DB, &database)
                .env(CHILD_TAG, tag)
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()
                .expect("spawn child")
        })
        .collect();
    for child in children {
        let output = child.wait_with_output().expect("wait child");
        assert!(
            output.status.success(),
            "child failed:\n{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }

    let store = memory_store::open(&database).expect("reopen");
    let written = store.list("project", 1_000).expect("list");
    let count = written
        .iter()
        .filter(|memory| memory.content.starts_with("child "))
        .count();
    assert_eq!(count, 300, "every child write is durable");
}

/// Restores a directory's mode on drop, so a failing assertion cannot leave an
/// unreadable scratch directory behind.
struct RestoreMode {
    path: PathBuf,
}

impl RestoreMode {
    /// Removes all access to `path`. `None` when the process is not subject to
    /// permissions (root), where the scenario cannot be produced.
    fn deny(path: &Path, probe: &Path) -> Option<Self> {
        let guard = Self {
            path: path.to_path_buf(),
        };
        fs::set_permissions(path, fs::Permissions::from_mode(0o000)).expect("chmod 000");
        if fs::metadata(probe).is_ok() {
            return None;
        }
        Some(guard)
    }
}

impl Drop for RestoreMode {
    fn drop(&mut self) {
        let _ = fs::set_permissions(&self.path, fs::Permissions::from_mode(0o755));
    }
}

#[test]
fn explicit_embedded_reads_fail_when_the_database_cannot_be_inspected() {
    let root = scratch("unreadable-parent");
    let data = root.join("data");
    let database = data.join("memory.db");
    let port = EmbeddedPort::at(database.clone());
    port.ensure_entity("Ann", "person")
        .expect("seed by a write");

    // No search permission on the parent: the database exists, but its
    // metadata cannot be read. That is an error, not an empty store.
    let Some(_restore) = RestoreMode::deny(&data, &database) else {
        return;
    };

    let list = port.list_entities().expect_err("list must not be empty");
    assert!(list.contains("failed to inspect memory database"), "{list}");
    let neighbors = port.get_neighbors("Ann").expect_err("neighbors");
    assert!(neighbors.contains("failed to inspect"), "{neighbors}");
    assert!(!neighbors.contains("not found"), "{neighbors}");
    let shown = port.show_entity("Ann").expect_err("show");
    assert!(shown.contains("failed to inspect"), "{shown}");
    let candidates = port.resolve_candidates("Ann").expect_err("candidates");
    assert!(candidates.contains("failed to inspect"), "{candidates}");
    let Err(opened) = memory_store::open_existing(&database) else {
        panic!("open_existing must fail");
    };
    assert!(opened.contains("failed to inspect"), "{opened}");
    let written = port.ensure_entity("Bob", "person").expect_err("write");
    assert!(written.contains("failed to inspect"), "{written}");
}
