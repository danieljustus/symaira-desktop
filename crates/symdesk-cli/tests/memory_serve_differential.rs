//! Differential of the memory HTTP API (plan P8): the same request corpus
//! against `symbrain memory serve` and against `symdesk serve --memory`, each on
//! a byte-identical copy of Brain's recorded oracle seed database, compared
//! response by response and by the resulting database rows.
//!
//! The corpus mirrors the route matrix of Brain's `memory_serve_oracle` (all 13
//! routes: status, authentication failures, role matrix, list/get/search/rules/
//! entities, set/delete, sync changes/apply/relay, revocation, CORS/CSRF/Host
//! guard, body limit) and nothing here edits a Brain fixture or oracle.
//!
//! Documented, tolerated differences (nothing else is):
//! * `Date`, `Connection`, `Transfer-Encoding` and header-name order: HTTP
//!   framing of two different servers, not application data. `Content-Length`
//!   is compared when both send it and the body was not rewritten by the
//!   normalisers below;
//! * the `version` of the public status route: each server reports its own
//!   binary's version (`dev` for `symbrain`, Desktop's for `symdesk`; the
//!   latter is pinned in `serve_memory.rs`);
//! * generated memory ids (per process UUIDs, mapped to `<NEWn>` in order of
//!   first appearance), `server_time` and latency values, and instants after the
//!   seed was written (wall clock, mapped to `<WALL>`);
//! * **`GET /api/status` without a valid credential** (review I1): Brain's
//!   route is public (200), the mount's is not, because the self-host server
//!   adds no unauthenticated endpoint. Such a step (`gated_like`) must be 200 on
//!   Brain and, on the mount, exactly the answer the mount gives the same
//!   credential on `/api/stats` (the owner's own 401). With a valid JWT the
//!   route is byte-identical on both. This is the only behavioural difference;
//! * a path that is none of the 13 routes is each server's own not-found page
//!   (the mount forwards it to Desktop's router): not in the corpus (the
//!   routing negatives are in `serve_memory.rs`).
//!
//! The Brain binary is `target/<profile>/symbrain` next to the test's `symdesk`
//! (see `support/memory_serve.rs::symbrain`). The seed is copied to a scratch
//! directory before anything opens it: SQLite writes `-shm`/`-wal` sidecars next
//! to a database it opens, and none may appear in the source tree.
#![cfg(feature = "embedded-memory")]

#[path = "support/memory_serve.rs"]
mod harness;
use harness::*;

use regex::Regex;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    net::TcpStream,
    path::Path,
    process::{Child, Command, Stdio},
    time::{Duration, Instant, SystemTime},
};

const FIXED_TIME: &str = "2030-01-02T03:04:05Z";
/// Headers that are framing of the two servers, not application data.
const FRAMING: &[&str] = &["date", "connection", "transfer-encoding", "content-length"];

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

struct Brain {
    child: Child,
    port: u16,
}

impl Brain {
    fn start(root: &Path) -> Self {
        let port = free_port();
        let child = Command::new(symbrain())
            .env_clear()
            .env("HOME", root.join("home"))
            .env("XDG_CONFIG_HOME", root.join("cfg"))
            .env("XDG_DATA_HOME", root.join("data"))
            .env("XDG_CACHE_HOME", root.join("cache"))
            .env("PATH", "/usr/bin:/bin")
            .env("TZ", "UTC")
            .env("JWT_SECRET_KEY", SECRET)
            .env("SYMMEMORY_OLLAMA_URL", "http://127.0.0.1:1/api/embeddings")
            .current_dir(root)
            .args(["memory", "serve", "--port", &port.to_string()])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut brain = Self { child, port };
        let deadline = Instant::now() + Duration::from_secs(30);
        while TcpStream::connect(("127.0.0.1", port)).is_err() {
            assert!(Instant::now() < deadline, "symbrain did not listen");
            assert!(brain.child.try_wait().unwrap().is_none(), "symbrain exited");
            std::thread::sleep(Duration::from_millis(20));
        }
        brain
    }

    fn stop(mut self) {
        let _ = Command::new("/bin/kill")
            .args(["-TERM", &self.child.id().to_string()])
            .status();
        let _ = self.child.wait();
    }
}

impl Drop for Brain {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[derive(Clone, Copy)]
enum Auth {
    None,
    Reader,
    Writer,
    Nobody,
}

struct Step {
    name: &'static str,
    method: &'static str,
    target: String,
    auth: Auth,
    headers: Vec<(&'static str, String)>,
    body: Option<String>,
    /// Remember `field` of the JSON reply as `{key}` for later steps.
    capture: Option<(&'static str, &'static str)>,
    /// The documented difference (module docs): Brain answers 200, the mount
    /// answers like this earlier step of its own.
    gated_like: Option<&'static str>,
}

fn step(
    name: &'static str,
    method: &'static str,
    target: &str,
    auth: Auth,
    body: Option<&str>,
) -> Step {
    Step {
        name,
        method,
        target: target.to_owned(),
        auth,
        headers: Vec::new(),
        body: body.map(str::to_owned),
        capture: None,
        gated_like: None,
    }
}

impl Step {
    fn header(mut self, name: &'static str, value: &str) -> Self {
        self.headers.push((name, value.to_owned()));
        self
    }

    fn capture(mut self, key: &'static str, field: &'static str) -> Self {
        self.capture = Some((key, field));
        self
    }

    fn gated_like(mut self, reference: &'static str) -> Self {
        self.gated_like = Some(reference);
        self
    }
}

/// The corpus. `{m1}`..`{m3}` are seeded ids, `{s0}`/`{s1}`/`{cursor}` come from
/// earlier replies of the same server.
fn corpus() -> Vec<Step> {
    use Auth::{Nobody, None as Anon, Reader, Writer};
    let apply = format!(
        r#"{{"memories":[{{"id":"11111111-1111-4111-8111-111111111111","content":"pushed memory for bob@example.org","scope":"global","metadata":{{"k":"v","token":"Abc123_def-456.GhIjKlMnOp"}},"embedding":null,"created_at":"{FIXED_TIME}","updated_at":"{FIXED_TIME}","created_by":"peer","kind":"note","review_status":"approved","tier":"long_term","access_count":3,"importance":0.5}},{{"id":"","content":"no id"}},{{"id":"not-a-uuid","content":"bad id"}},{{"id":"22222222-2222-4222-8222-222222222222","scope":"galaxy","content":"bad scope"}},{{"id":"{{m1}}","content":"older update","scope":"global","updated_at":"2001-01-01T00:00:00Z","created_at":"2001-01-01T00:00:00Z"}}],"deleted":[{{"id":"{{m3}}","deleted_at":"{FIXED_TIME}"}},{{"id":"33333333-3333-4333-8333-333333333333","deleted_at":"{FIXED_TIME}"}},{{"id":"junk","deleted_at":"{FIXED_TIME}"}},{{"id":"","deleted_at":"{FIXED_TIME}"}}]}}"#
    );
    let relay = r#"{"blobs":[{"id":"b1","updated_at":"2030-01-02T03:04:05.123456789Z","blob":"aGVsbG8="},{"id":"b2","updated_at":"2030-01-02T03:04:06Z","blob":"d29ybGQ="},{"id":"","blob":"eA=="},{"id":"b3","updated_at":"2030-01-02T03:04:07Z","blob":""}]}"#;
    vec![
        // authentication failures (the references of the status steps below)
        step("stats-no-auth", "GET", "/api/stats", Anon, None),
        step("stats-head-no-auth", "HEAD", "/api/stats", Anon, None),
        step("stats-basic", "GET", "/api/stats", Anon, None).header("Authorization", "Basic abc"),
        step("stats-garbage", "GET", "/api/stats", Anon, None)
            .header("Authorization", "Bearer abc"),
        step("stats-wrong-key", "GET", "/api/stats", Anon, None)
            .header("Authorization", "Bearer {wrong_key}"),
        // status and the method matrix on it: Brain's is public, the mount's is
        // authenticated (the documented difference); with a JWT they are equal
        step("status", "GET", "/api/status", Anon, None).gated_like("stats-no-auth"),
        step("status-head", "HEAD", "/api/status", Anon, None).gated_like("stats-head-no-auth"),
        step("status-post", "POST", "/api/status", Anon, Some("{}"))
            .header("X-Requested-With", "XMLHttpRequest")
            .gated_like("stats-no-auth"),
        step("status-basic", "GET", "/api/status", Anon, None)
            .header("Authorization", "Basic abc")
            .gated_like("stats-basic"),
        step("status-garbage", "GET", "/api/status", Anon, None)
            .header("Authorization", "Bearer abc")
            .gated_like("stats-garbage"),
        step("status-wrong-key", "GET", "/api/status", Anon, None)
            .header("Authorization", "Bearer {wrong_key}")
            .gated_like("stats-wrong-key"),
        step("status-reader", "GET", "/api/status", Reader, None),
        step("status-writer", "GET", "/api/status", Writer, None),
        step("status-nobody", "GET", "/api/status", Nobody, None),
        step("status-reader-head", "HEAD", "/api/status", Reader, None),
        step("status-reader-post", "POST", "/api/status", Reader, Some("{}"))
            .header("X-Requested-With", "XMLHttpRequest"),
        step("stats-expired", "GET", "/api/stats", Anon, None)
            .header("Authorization", "Bearer {expired}"),
        step("stats-wrong-issuer", "GET", "/api/stats", Anon, None)
            .header("Authorization", "Bearer {wrong_issuer}"),
        // reads
        step("stats", "GET", "/api/stats", Reader, None),
        step("stats-post", "POST", "/api/stats", Reader, Some("{}")),
        step("list", "GET", "/api/list", Reader, None),
        step("list-limit", "GET", "/api/list?limit=2&offset=1", Reader, None),
        step("list-scope", "GET", "/api/list?scope=project", Reader, None),
        step("list-bad-limit", "GET", "/api/list?limit=abc", Reader, None),
        step("get", "GET", "/api/get?id={m1}", Reader, None),
        step("get-missing", "GET", "/api/get?id=nope", Reader, None),
        step("get-no-id", "GET", "/api/get", Reader, None),
        step("get-restricted", "GET", "/api/get?id={m3}&client_id=blocked", Reader, None),
        step("get-post", "POST", "/api/get?id={m1}", Reader, Some("{}")),
        step("rules", "GET", "/api/rules", Reader, None),
        step("rules-scope", "GET", "/api/rules?scope=project", Reader, None),
        step("entities", "GET", "/api/entities", Reader, None),
        step("entities-post", "POST", "/api/entities", Reader, Some("{}")),
        step("search", "POST", "/api/search", Reader, Some(r#"{"query":"alpha rocket"}"#)),
        step(
            "search-limit",
            "POST",
            "/api/search",
            Reader,
            Some(r#"{"query":"garden journal","limit":1}"#),
        ),
        step(
            "search-miss",
            "POST",
            "/api/search",
            Reader,
            Some(r#"{"query":"zzzz qqqq","scope":"session"}"#),
        ),
        step("search-bad-json", "POST", "/api/search", Reader, Some("{")),
        step("search-type-error", "POST", "/api/search", Reader, Some(r#"{"limit":"x"}"#)),
        step("search-get", "GET", "/api/search", Reader, None),
        // writes
        step("set-read-only", "POST", "/api/set", Reader, Some(r#"{"content":"nope"}"#)),
        step("set-get", "GET", "/api/set", Writer, None),
        step("set-bad-json", "POST", "/api/set", Writer, Some("[]")),
        step(
            "set-bad-scope",
            "POST",
            "/api/set",
            Writer,
            Some(r#"{"content":"x","scope":"galaxy"}"#),
        ),
        step(
            "set-ok",
            "POST",
            "/api/set",
            Writer,
            Some(r#"{"content":"omega quartz lantern","metadata":{"team":"blue","sensitivity":"public"}}"#),
        )
        .capture("s0", "id"),
        step(
            "set-pii",
            "POST",
            "/api/set",
            Writer,
            Some(r#"{"content":"mail bob@example.org the key sk-abc...stuv","scope":"user","metadata":{"phone":"+49 170 1234567"},"session_id":"sess-1","entities":["Bob","alice"]}"#),
        )
        .capture("s1", "id"),
        step(
            "set-working",
            "POST",
            "/api/set",
            Writer,
            Some(r#"{"content":"ephemeral kumquat","working":true}"#),
        ),
        step(
            "set-unknown-subject",
            "POST",
            "/api/set",
            Nobody,
            Some(r#"{"content":"sigma lattice"}"#),
        ),
        step("get-set-ok", "GET", "/api/get?id={s0}", Reader, None),
        step("get-set-pii", "GET", "/api/get?id={s1}", Reader, None),
        step("list-after-set", "GET", "/api/list", Reader, None),
        step("delete-no-id", "DELETE", "/api/delete", Writer, None),
        step("delete-not-found", "DELETE", "/api/delete?id=nope", Writer, None),
        step("delete-get", "GET", "/api/delete?id={s0}", Writer, None),
        step("delete-read-only", "DELETE", "/api/delete?id={s0}", Reader, None),
        step("delete-ok", "DELETE", "/api/delete?id={s0}", Writer, None),
        step("delete-post-ok", "POST", "/api/delete?id={s1}", Writer, Some("{}")),
        step("delete-again", "DELETE", "/api/delete?id={s0}", Writer, None),
        // sync
        step("changes", "GET", "/api/sync/changes", Reader, None),
        step("changes-limit", "GET", "/api/sync/changes?limit=2", Reader, None),
        step(
            "changes-embeddings",
            "GET",
            "/api/sync/changes?limit=1&include_embeddings=true",
            Reader,
            None,
        ),
        step("changes-bad-since", "GET", "/api/sync/changes?since=yesterday", Reader, None),
        step("changes-policy", "GET", "/api/sync/changes?max_sensitivity=public", Reader, None),
        step("changes-post", "POST", "/api/sync/changes", Reader, Some("{}")),
        step("changes-page", "GET", "/api/sync/changes?limit=1", Reader, None)
            .capture("cursor", "next_cursor"),
        step("changes-cursor", "GET", "/api/sync/changes?limit=1&cursor={cursor}", Reader, None),
        step("apply-read-only", "POST", "/api/sync/apply", Reader, Some(&apply)),
        step("apply-get", "GET", "/api/sync/apply", Writer, None),
        step("apply-bad-json", "POST", "/api/sync/apply", Writer, Some(r#"{"memories":[{"id":1}]}"#)),
        step("apply-not-object", "POST", "/api/sync/apply", Writer, Some("[]")),
        step("apply-ok", "POST", "/api/sync/apply", Writer, Some(&apply)),
        step("apply-again", "POST", "/api/sync/apply", Writer, Some(&apply)),
        step("changes-after-apply", "GET", "/api/sync/changes?since=2029-01-01T00:00:00Z", Reader, None),
        step("relay-read-only", "POST", "/api/sync/relay", Reader, Some(relay)),
        step("relay-post", "POST", "/api/sync/relay", Writer, Some(relay)),
        step("relay-bad-blob", "POST", "/api/sync/relay", Writer, Some(r#"{"blobs":[{"id":"x","blob":"***"}]}"#)),
        step("relay-get", "GET", "/api/sync/relay", Writer, None),
        step("relay-get-since", "GET", "/api/sync/relay?since=2030-01-02T03:04:05.5Z&limit=1", Writer, None),
        step("relay-delete", "DELETE", "/api/sync/relay", Writer, None),
        // revocation
        step("revoke-empty", "POST", "/api/token/revoke", Reader, Some("{}")),
        step("revoke-get", "GET", "/api/token/revoke", Reader, None),
        step("victim-before", "GET", "/api/stats", Anon, None).header("Authorization", "Bearer {victim}"),
        step("revoke-token", "POST", "/api/token/revoke", Reader, Some(r#"{"token":"{victim}"}"#)),
        step("victim-after", "GET", "/api/stats", Anon, None).header("Authorization", "Bearer {victim}"),
        // CORS, CSRF, Host guard, body limit
        step("preflight-extension", "OPTIONS", "/api/list", Anon, None)
            .header("Origin", "chrome-extension://abc"),
        step("preflight-no-origin", "OPTIONS", "/api/list", Anon, None),
        step("preflight-web", "OPTIONS", "/api/list", Anon, None).header("Origin", "https://evil.example"),
        step("csrf-blocked", "POST", "/api/search", Anon, Some("{}")),
        step("csrf-xhr", "POST", "/api/search", Anon, Some("{}")).header("X-Requested-With", "XMLHttpRequest"),
        step("host-evil", "GET", "/api/status", Anon, None).header("Host", "evil.example"),
        step("host-localhost", "GET", "/api/status", Anon, None)
            .header("Host", "localhost:1")
            .gated_like("stats-no-auth"),
        step("host-localhost-reader", "GET", "/api/status", Reader, None)
            .header("Host", "localhost:1"),
        step("body-too-large", "POST", "/api/search", Reader, Some(&format!(r#"{{"query":"{}"}}"#, "a".repeat(1 << 20)))),
    ]
}

#[derive(Debug, PartialEq, Eq)]
struct Observation {
    name: &'static str,
    status: u16,
    headers: BTreeMap<String, String>,
    body: String,
    length: Option<String>,
    gated_like: Option<&'static str>,
}

struct Context {
    ids: BTreeMap<&'static str, String>,
    seeded: BTreeMap<&'static str, String>,
    keep: BTreeSet<String>,
    new_ids: Vec<String>,
    seeded_at: String,
    tokens: BTreeMap<&'static str, String>,
}

impl Context {
    fn substitute(&self, text: &str) -> String {
        let mut out = text.to_owned();
        for (key, value) in self.seeded.iter().chain(self.ids.iter()) {
            out = out.replace(&format!("{{{key}}}"), value);
        }
        for (key, value) in &self.tokens {
            out = out.replace(&format!("{{{key}}}"), value);
        }
        out
    }

    fn normalise(&mut self, text: &str) -> String {
        let uuid =
            Regex::new(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}").unwrap();
        let mut out = text.to_owned();
        for found in uuid.find_iter(text) {
            let id = found.as_str().to_owned();
            if self.keep.contains(&id) {
                continue;
            }
            let index = self
                .new_ids
                .iter()
                .position(|seen| *seen == id)
                .unwrap_or_else(|| {
                    self.new_ids.push(id.clone());
                    self.new_ids.len() - 1
                });
            out = out.replace(&id, &format!("<NEW{index}>"));
        }
        let version = Regex::new(r#""version":"[^"]*""#).unwrap();
        out = version.replace_all(&out, r#""version":"<V>""#).into_owned();
        let time = Regex::new(r#""server_time":"[^"]*""#).unwrap();
        out = time
            .replace_all(&out, r#""server_time":"<T>""#)
            .into_owned();
        let latency = Regex::new(r#""(avg_latency_ms|AvgOllamaMs)":[0-9.e+-]+"#).unwrap();
        out = latency.replace_all(&out, r#""$1":<N>"#).into_owned();
        let instant =
            Regex::new(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})").unwrap();
        let seeded_at = self.seeded_at.clone();
        instant
            .replace_all(&out, |caps: &regex::Captures| {
                let stamp = &caps[0];
                if stamp[..19] >= seeded_at[..19] && stamp < "2029" {
                    "<WALL>".to_owned()
                } else {
                    stamp.to_owned()
                }
            })
            .into_owned()
    }
}

fn run(port: u16, seed: &Path) -> Vec<Observation> {
    let connection =
        rusqlite::Connection::open_with_flags(seed, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .unwrap();
    let id_of = |like: &str| -> String {
        connection
            .query_row(
                "SELECT id FROM memories WHERE content LIKE ?1 ORDER BY created_at LIMIT 1",
                [like],
                |row| row.get(0),
            )
            .unwrap()
    };
    let seeded = BTreeMap::from([
        ("m1", id_of("contact alice%")),
        ("m2", id_of("beta garden%")),
        ("m3", id_of("gamma harbor%")),
    ]);
    let mut keep: BTreeSet<String> = seeded.values().cloned().collect();
    for id in [
        "11111111-1111-4111-8111-111111111111",
        "22222222-2222-4222-8222-222222222222",
        "33333333-3333-4333-8333-333333333333",
        "44444444-4444-4444-8444-444444444444",
    ] {
        keep.insert(id.to_owned());
    }
    let expired = {
        // exp in the past: signed like `jwt`, by hand through a minimal copy.
        let now = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        jwt_with(
            SECRET,
            "reader",
            "symaira-memory",
            now.saturating_sub(7200),
            now - 10,
        )
    };
    let tokens = BTreeMap::from([
        ("wrong_key", jwt("another-secret", "reader")),
        ("expired", expired),
        (
            "wrong_issuer",
            jwt_with(SECRET, "reader", "other", 0, u64::MAX / 4),
        ),
        ("victim", jwt(SECRET, "victim")),
    ]);
    let seeded_at = time::OffsetDateTime::now_utc()
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap();
    let mut context = Context {
        ids: BTreeMap::new(),
        seeded,
        keep,
        new_ids: Vec::new(),
        seeded_at,
        tokens,
    };
    let reader = jwt(SECRET, "reader");
    let writer = jwt(SECRET, "writer");
    let nobody = jwt(SECRET, "nobody");
    let kept_headers = |reply: &Reply| -> BTreeMap<String, String> {
        reply
            .headers
            .iter()
            .filter(|(key, _)| !FRAMING.contains(&key.as_str()))
            .cloned()
            .collect()
    };
    let mut observations = Vec::new();
    for (index, step) in corpus().into_iter().enumerate() {
        // The shipped limiter allows a burst of 20 and then 100/minute per peer.
        if index > 17 {
            std::thread::sleep(Duration::from_millis(640));
        }
        let target = context.substitute(&step.target);
        let body = step.body.as_deref().map(|body| context.substitute(body));
        let mut headers: Vec<(&str, String)> = step
            .headers
            .iter()
            .map(|(name, value)| (*name, context.substitute(value)))
            .collect();
        match step.auth {
            Auth::None => {}
            Auth::Reader => headers.push(("Authorization", format!("Bearer {reader}"))),
            Auth::Writer => headers.push(("Authorization", format!("Bearer {writer}"))),
            Auth::Nobody => headers.push(("Authorization", format!("Bearer {nobody}"))),
        }
        let borrowed: Vec<(&str, &str)> = headers.iter().map(|(k, v)| (*k, v.as_str())).collect();
        let reply = request(port, step.method, &target, &borrowed, body.as_deref());
        if let Some((key, field)) = step.capture
            && let Ok(json) = serde_json::from_str::<Value>(reply.body.trim())
            && let Some(value) = json.get(field).and_then(Value::as_str)
        {
            let value = value.replace('=', "%3D").replace('+', "%2B");
            context.ids.insert(key, value);
        }
        // The generated id of a capture is normalised like every other one.
        let normalised = context.normalise(&reply.body);
        // The status route carries each server's own version, so its length
        // (also the one a HEAD announces) is not comparable.
        let rewritten = normalised != reply.body || step.target.starts_with("/api/status");
        observations.push(Observation {
            name: step.name,
            status: reply.status,
            headers: kept_headers(&reply),
            body: normalised,
            length: if rewritten {
                None
            } else {
                reply.header("content-length").map(str::to_owned)
            },
            gated_like: step.gated_like,
        });
    }
    observations
}

/// Rows both servers must have written, wall-clock columns left out.
fn database(path: &Path) -> Vec<String> {
    let connection =
        rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
            .unwrap();
    let mut rows = Vec::new();
    let mut collect = |sql: &str, columns: usize| {
        let mut statement = connection
            .prepare(sql)
            .unwrap_or_else(|e| panic!("{sql}: {e}"));
        let mut found = statement
            .query_map([], |row| {
                (0..columns)
                    .map(|index| {
                        row.get::<_, rusqlite::types::Value>(index)
                            .map(|value| format!("{value:?}"))
                    })
                    .collect::<Result<Vec<_>, _>>()
                    .map(|cells| cells.join(" | "))
            })
            .unwrap()
            .collect::<Result<Vec<_>, _>>()
            .unwrap();
        found.sort();
        rows.push(format!("{sql}\n{}", found.join("\n")));
    };
    // Generated ids and wall-clock columns are left out.
    collect(
        "SELECT content, scope, kind, importance, tier, review_status, content_hash, \
         retired_at IS NOT NULL, created_by FROM memories",
        9,
    );
    collect("SELECT id, content, scope FROM rules", 3);
    collect("SELECT name, type FROM entities", 2);
    collect("SELECT op, count(*) FROM sync_oplog GROUP BY op", 2);
    collect("SELECT count(*) FROM jwt_revocations", 1);
    rows
}

#[test]
fn desktop_mounts_the_memory_api_with_the_responses_of_symbrain_memory_serve() {
    let brain_root = scratch("diff-brain");
    let desktop_root = scratch("diff-desktop");
    install_seed(&brain_root);
    install_seed(&desktop_root);
    // The corpus reads the seed's ids: from a private copy, never from the
    // recorded fixture itself (opening a WAL database writes sidecars next to it).
    let seed = scratch("diff-seed").join("seed.db");
    std::fs::copy(Path::new(env!("CARGO_MANIFEST_DIR")).join(SEED_DB), &seed).unwrap();
    let brain = Brain::start(&brain_root);
    let desktop = Running::start(&desktop_root, &["--memory"], &[]);
    let (brain_port, desktop_port) = (brain.port, desktop.port);
    // Both servers run the corpus at the same time (each paced for its own limiter).
    let (expected, actual) = std::thread::scope(|scope| {
        let on_brain = scope.spawn(|| run(brain_port, &seed));
        let on_desktop = scope.spawn(|| run(desktop_port, &seed));
        (on_brain.join().unwrap(), on_desktop.join().unwrap())
    });
    brain.stop();
    assert_eq!(desktop.terminate(), Some(0));
    assert_eq!(expected.len(), actual.len());
    assert!(expected.len() > 60, "corpus shrank to {}", expected.len());
    let mut differences = Vec::new();
    let mut gated = 0;
    for (brain, desktop) in expected.iter().zip(&actual) {
        if let Some(reference) = brain.gated_like {
            // The documented difference: Brain's public 200 against the mount's
            // own authentication answer, which must be the reference's.
            gated += 1;
            let expected_answer = actual
                .iter()
                .find(|observation| observation.name == reference)
                .unwrap_or_else(|| panic!("{}: no step {reference}", brain.name));
            if brain.status != 200
                || desktop.status != 401
                || (desktop.status, &desktop.headers, &desktop.body)
                    != (
                        expected_answer.status,
                        &expected_answer.headers,
                        &expected_answer.body,
                    )
            {
                differences.push(format!(
                    "{} (documented difference, like {reference}):\n  symbrain: {brain:?}\n  symdesk:  {desktop:?}\n  reference: {expected_answer:?}",
                    brain.name
                ));
            }
            continue;
        }
        if brain.status != desktop.status
            || brain.headers != desktop.headers
            || brain.body != desktop.body
            || (brain.length.is_some()
                && desktop.length.is_some()
                && brain.length != desktop.length)
        {
            differences.push(format!(
                "{}:\n  symbrain: {brain:?}\n  symdesk:  {desktop:?}",
                brain.name
            ));
        }
    }
    assert!(
        differences.is_empty(),
        "{} of {} responses differ:\n{}",
        differences.len(),
        expected.len(),
        differences.join("\n")
    );
    assert_eq!(
        gated, 7,
        "the documented difference covers these steps only"
    );
    // The corpus must have exercised both outcomes of the interesting routes.
    let statuses: BTreeSet<u16> = expected.iter().map(|o| o.status).collect();
    for status in [200, 400, 401, 403, 404, 405, 413] {
        assert!(
            statuses.contains(&status),
            "no {status} in the corpus: {statuses:?}"
        );
    }
    assert_eq!(
        database(&brain_root.join("data/symbrain/memory/default.db")),
        database(&desktop_root.join("data/symbrain/memory/default.db")),
        "the databases the two servers wrote differ"
    );
    let _ = std::fs::remove_dir_all(seed.parent().unwrap());
    let _ = std::fs::remove_dir_all(&brain_root);
    let _ = std::fs::remove_dir_all(&desktop_root);
}

/// A JWT with explicit `iss` and `iat`/`exp` seconds (the helper in the harness
/// signs one hour from now with Brain's issuer).
fn jwt_with(secret: &str, sub: &str, iss: &str, iat: u64, exp: u64) -> String {
    use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
    let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload = URL_SAFE_NO_PAD.encode(format!(
        r#"{{"jti":"jti-{sub}-{iss}","iss":"{iss}","sub":"{sub}","iat":{iat},"exp":{exp}}}"#
    ));
    let signature = URL_SAFE_NO_PAD.encode(hmac(
        secret.as_bytes(),
        format!("{header}.{payload}").as_bytes(),
    ));
    format!("{header}.{payload}.{signature}")
}
