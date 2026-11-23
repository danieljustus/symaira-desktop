//! `symdesk serve --memory` (plan P8): Brain's memory API mounted in the
//! self-host server as an opt-in module.
//!
//! What is pinned here, through the real `symdesk` process:
//! * module off (the default): the 13 memory paths are the server's ordinary
//!   404, nothing is created on disk;
//! * module on: the memory owner answers exactly its routes, authenticated by
//!   its own JWT layer; Desktop's admin, worker and named-user bearer tokens
//!   are refused there (401 *by the memory owner*) and a valid memory JWT is
//!   refused on every `/api/v1` route (401 *by Desktop's authenticator*);
//! * decision D6: a non-loopback or TLS listener (a single TLS field included)
//!   is refused before anything is created, whichever of flag, environment or
//!   Home Assistant option asked;
//! * review I1: `GET /api/status` is no public endpoint of the mount (the one
//!   documented difference to `symbrain memory serve`): it answers the memory
//!   owner's own authentication, and Brain's sync client, which never calls it,
//!   syncs against the mount;
//! * review I3/M3: an explicit Home Assistant `memory_enabled: false` beats the
//!   environment; a wrong-typed value is skipped (K4) and never turns it on;
//! * review M4: lookalike, case, encoded and dot-segment paths, `HEAD`,
//!   `OPTIONS` and method-override headers reach neither the other side nor
//!   the data.
//!
//! The wire differential against `symbrain memory serve` is
//! `memory_serve_differential.rs`.
#[path = "support/memory_serve.rs"]
mod harness;
use harness::*;

use std::{io::Read, path::Path, process::Stdio, time::Duration};
#[cfg(feature = "embedded-memory")]
use std::{io::Write, net::TcpStream};

// ---------------------------------------------------------------------------
// module off
// ---------------------------------------------------------------------------

#[test]
fn module_off_serves_no_memory_route_and_creates_nothing() {
    let root = scratch("off");
    install_seed(&root);
    let secret = jwt_secret_file(&root);
    assert!(!secret.exists());
    let server = Running::start(&root, &[], &[]);
    // The control: a path no module could own.
    let control = server.request("GET", "/api/not-a-memory-route", &[], None);
    assert_eq!(control.status, 404);
    let token = jwt(SECRET, "writer");
    for route in MEMORY_ROUTES {
        for method in ["GET", "POST"] {
            // Anonymous, with a valid memory JWT and with the Desktop admin
            // token: all the server's ordinary not-found, byte for byte.
            for bearer in [None, Some(token.as_str()), Some(ADMIN)] {
                let headers: Vec<(&str, String)> = bearer
                    .map(|b| vec![("Authorization", format!("Bearer {b}"))])
                    .unwrap_or_default();
                let borrowed: Vec<(&str, &str)> =
                    headers.iter().map(|(k, v)| (*k, v.as_str())).collect();
                let body = (method == "POST").then_some("{}");
                let reply = server.request(method, route, &borrowed, body);
                let expected = server.request(method, "/api/not-a-memory-route", &borrowed, body);
                assert_eq!(
                    (reply.status, &reply.body, &reply.headers_without_date()),
                    (
                        expected.status,
                        &expected.body,
                        &expected.headers_without_date()
                    ),
                    "{method} {route} with {bearer:?}"
                );
            }
        }
    }
    assert!(!secret.exists(), "no signing secret is created while off");
    assert_eq!(server.terminate(), Some(0));
}

#[test]
fn module_off_creates_no_database_when_none_exists() {
    let root = scratch("off-empty");
    let server = Running::start(&root, &[], &[]);
    assert_eq!(server.request("GET", "/healthz", &[], None).status, 200);
    assert!(!memory_db(&root).exists());
    assert!(!jwt_secret_file(&root).exists());
    assert_eq!(server.terminate(), Some(0));
}

#[test]
fn explicit_false_beats_the_environment_and_the_options_file() {
    let root = scratch("false-wins");
    let options = root.join("options.json");
    std::fs::write(&options, r#"{"memory_enabled":true}"#).unwrap();
    let option_argument = format!("--internal-ha-options={}", options.display());
    // Both the environment and the options file ask for the module; the flag
    // says no. `0.0.0.0` would be refused if the module were on.
    let server = Running::start(
        &root,
        &["--memory=false", "--listen", "0.0.0.0:0", &option_argument],
        &[("SYMDESK_SERVE_MEMORY", "true")],
    );
    let reply = server.request("GET", "/api/status", &[], None);
    assert_eq!(reply.status, 404);
    assert!(!memory_db(&root).exists());
    assert_eq!(server.terminate(), Some(0));
}

/// Starts with an options file holding `options` and returns the server.
fn start_with_options(
    label: &str,
    options: &str,
    args: &[&str],
    envs: &[(&str, &str)],
) -> (std::path::PathBuf, Running) {
    let root = scratch(label);
    let file = root.join("options.json");
    std::fs::write(&file, options).unwrap();
    let option_argument = format!("--internal-ha-options={}", file.display());
    let mut all = args.to_vec();
    all.push(&option_argument);
    let server = Running::start(&root, &all, envs);
    (root, server)
}

#[test]
fn an_explicit_false_in_the_options_file_beats_the_environment() {
    // Review I3. The environment asks for the module, the options file says no;
    // `0.0.0.0` would be refused if the module were on.
    let (root, server) = start_with_options(
        "ha-false",
        r#"{"memory_enabled":false}"#,
        &["--listen", "0.0.0.0:0"],
        &[("SYMDESK_SERVE_MEMORY", "true")],
    );
    assert_eq!(server.request("GET", "/api/status", &[], None).status, 404);
    assert!(!memory_db(&root).exists(), "no database was opened");
    assert!(!jwt_secret_file(&root).exists(), "no secret was created");
    assert_eq!(server.terminate(), Some(0));
    // The key's case does not matter (Go's decoder), the last duplicate wins.
    let (root, server) = start_with_options(
        "ha-false-case",
        r#"{"memory_enabled":true,"Memory_Enabled":false}"#,
        &["--listen", "0.0.0.0:0"],
        &[("SYMDESK_SERVE_MEMORY", "1")],
    );
    assert_eq!(server.request("GET", "/api/status", &[], None).status, 404);
    assert!(!memory_db(&root).exists());
    assert_eq!(server.terminate(), Some(0));
}

#[test]
fn a_wrong_typed_memory_option_is_skipped_and_never_turns_the_module_on() {
    // Review M3 / K4: Go's decoder skips a field of the wrong type. The
    // module therefore stays off (fails closed) unless something else asks.
    for value in [r#""true""#, "1", "null", "[true]", r#""false""#] {
        let options = format!(r#"{{"memory_enabled":{value}}}"#);
        let (root, server) =
            start_with_options("ha-wrong", &options, &["--listen", "0.0.0.0:0"], &[]);
        assert_eq!(
            server.request("GET", "/api/status", &[], None).status,
            404,
            "{value}"
        );
        assert!(!memory_db(&root).exists(), "{value}");
        assert_eq!(server.terminate(), Some(0));
    }
    // The skipped value leaves the decision to the environment, as an absent
    // key would: here the module is on (so a non-loopback listener is refused).
    let root = scratch("ha-wrong-env");
    let options = root.join("options.json");
    std::fs::write(
        &options,
        r#"{"memory_enabled":"false","listen":"0.0.0.0:0"}"#,
    )
    .unwrap();
    let option_argument = format!("--internal-ha-options={}", options.display());
    refused(
        &root,
        &[&option_argument],
        &[("SYMDESK_SERVE_MEMORY", "true")],
        "needs a loopback listener",
    );
}

// ---------------------------------------------------------------------------
// module on
// ---------------------------------------------------------------------------

#[cfg(feature = "embedded-memory")]
#[test]
fn module_on_answers_the_memory_routes_with_the_memory_owners_own_authentication() {
    let root = scratch("on");
    install_seed(&root);
    let server = Running::start(&root, &["--memory"], &[]);
    // Status is no public route of the mount (review I1): the memory owner's
    // own refusals, then its answer for a valid memory JWT.
    let anonymous_status = server.request("GET", "/api/status", &[], None);
    assert_eq!(anonymous_status.status, 401, "{}", anonymous_status.body);
    assert_eq!(
        anonymous_status.body.trim(),
        r#"{"code":"FORBIDDEN","error":"missing or invalid Authorization header"}"#
    );
    assert!(anonymous_status.header("www-authenticate").is_none());
    let reader_token = jwt(SECRET, "reader");
    memory_refusal(
        &server.bearer("GET", "/api/status", ADMIN),
        "the Desktop admin token on status",
    );
    memory_refusal(
        &server.bearer("GET", "/api/status", &jwt("another-secret", "reader")),
        "a token signed with another secret on status",
    );
    let status = server.bearer("GET", "/api/status", &reader_token);
    assert_eq!(status.status, 200, "{}", status.body);
    let status_json: serde_json::Value = serde_json::from_str(status.body.trim()).unwrap();
    assert_eq!(status_json["server"], "symaira-memory");
    assert_eq!(status_json["status"], "healthy");
    // The status route reports the serving binary: Desktop's version.
    let version = command(&root, &["--version"]).output().unwrap();
    let version = String::from_utf8(version.stdout).unwrap();
    assert_eq!(
        format!(
            "symdesk version {}",
            status_json["version"].as_str().unwrap()
        ),
        version.trim()
    );
    // Anonymous and malformed credentials: the memory owner's refusals.
    let anonymous = server.request("GET", "/api/stats", &[], None);
    assert_eq!(anonymous.status, 401);
    assert_eq!(
        anonymous.body.trim(),
        r#"{"code":"FORBIDDEN","error":"missing or invalid Authorization header"}"#
    );
    // Valid JWTs of the seeded profiles.
    let reader = jwt(SECRET, "reader");
    let writer = jwt(SECRET, "writer");
    for path in ["/api/stats", "/api/list", "/api/rules", "/api/entities"] {
        let reply = server.bearer("GET", path, &reader);
        assert_eq!(reply.status, 200, "{path}: {}", reply.body);
    }
    let denied = server.request(
        "POST",
        "/api/set",
        &[("Authorization", &format!("Bearer {reader}"))],
        Some(r#"{"content":"from a reader","scope":"global"}"#),
    );
    assert_eq!(denied.status, 403, "{}", denied.body);
    let stored = server.request(
        "POST",
        "/api/set",
        &[("Authorization", &format!("Bearer {writer}"))],
        Some(r#"{"content":"p8 memory over the self-host server","scope":"global","kind":"note"}"#),
    );
    assert_eq!(stored.status, 200, "{}", stored.body);
    let listed = server.bearer("GET", "/api/list", &reader);
    assert_eq!(listed.status, 200);
    assert!(
        listed.body.contains("p8 memory over the self-host server"),
        "{}",
        listed.body
    );
    // A route outside the 13 is still the server's ordinary not-found.
    let outside = server.request("GET", "/api/status/", &[], None);
    assert_eq!(outside.status, 404);
    // Desktop itself is untouched: its own credentials work on its own routes.
    assert_eq!(server.bearer("GET", "/api/v1/status", ADMIN).status, 200);
    assert_eq!(server.request("GET", "/healthz", &[], None).status, 200);
    assert!(memory_db(&root).exists());
    assert_eq!(server.terminate(), Some(0));
}

#[cfg(feature = "embedded-memory")]
#[test]
fn without_a_configured_secret_the_owner_creates_and_persists_its_own() {
    // `symbrain memory serve`'s secret chain: no `JWT_SECRET_KEY`, so the
    // persisted `jwt.secret` is created (0600 in a 0700 directory) when the
    // module starts, and signs what the owner then accepts.
    use std::os::unix::fs::PermissionsExt;
    let root = scratch("secret");
    install_seed(&root);
    let file = jwt_secret_file(&root);
    assert!(!file.exists());
    let server = Running::start(&root, &["--memory"], &[("JWT_SECRET_KEY", "")]);
    let secret = std::fs::read_to_string(&file).expect("persisted secret");
    let secret = secret.trim();
    assert_eq!(secret.len(), 64, "32 random bytes, hex");
    assert_eq!(file.metadata().unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(
        file.parent()
            .unwrap()
            .metadata()
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    let accepted = server.bearer("GET", "/api/stats", &jwt(secret, "reader"));
    assert_eq!(accepted.status, 200, "{}", accepted.body);
    // The configured-secret chain is not what signed it.
    memory_refusal(
        &server.bearer("GET", "/api/stats", &jwt(SECRET, "reader")),
        "a token signed with another secret",
    );
    assert_eq!(server.terminate(), Some(0));
    // A second start reuses the file (tokens survive a restart).
    let again = Running::start(&root, &["--memory"], &[("JWT_SECRET_KEY", "")]);
    assert_eq!(std::fs::read_to_string(&file).unwrap().trim(), secret);
    assert_eq!(
        again
            .bearer("GET", "/api/stats", &jwt(secret, "reader"))
            .status,
        200
    );
    assert_eq!(again.terminate(), Some(0));
}

#[cfg(feature = "embedded-memory")]
#[test]
fn desktop_credentials_are_refused_by_the_memory_owner() {
    let root = scratch("neg-desktop");
    install_seed(&root);
    let alice = named_user(&root);
    // One server per credential: the memory owner's limiter (a burst of 20 per
    // peer) would otherwise answer 429 for the later requests. Authentication
    // precedes the method check, so one method covers a route.
    for (name, token) in [
        ("admin", ADMIN),
        ("worker", WORKER),
        ("named user", alice.as_str()),
    ] {
        let server = Running::start(&root, &["--memory"], &[]);
        // Sanity: the credential is real on Desktop's own routes.
        match name {
            "worker" => assert_ne!(
                server.bearer("POST", "/api/v1/worker/lease", token).status,
                401,
                "the worker token is a Desktop credential"
            ),
            _ => assert_eq!(server.bearer("GET", "/api/v1/status", token).status, 200),
        }
        // `/api/status` included: it is no public route of the mount.
        for route in MEMORY_ROUTES {
            let reply = server.bearer("GET", route, token);
            memory_refusal(&reply, &format!("{name} token, GET {route}"));
        }
        if name == "admin" {
            // Nor does a Desktop token reach the data through a lookalike header.
            for header in [format!("bearer {ADMIN}"), ADMIN.to_owned(), String::new()] {
                let reply = server.request("GET", "/api/list", &[("Authorization", &header)], None);
                assert_eq!(reply.status, 401, "{header:?}: {}", reply.body);
                assert!(reply.header("www-authenticate").is_none());
            }
        }
        assert_eq!(server.terminate(), Some(0));
    }
}

#[cfg(feature = "embedded-memory")]
#[test]
fn memory_jwts_are_no_desktop_credential() {
    let root = scratch("neg-memory");
    install_seed(&root);
    // Desktop's authenticator throttles failed credentials (5 per 10 s per peer
    // and then 429), so each group of routes runs against a fresh server.
    let reader = jwt(SECRET, "reader");
    for routes in DESKTOP_ROUTES.chunks(4) {
        let server = Running::start(&root, &["--memory"], &[]);
        for (method, route) in routes {
            desktop_refusal(
                &server.bearer(method, route, &reader),
                &format!("reader jwt, {method} {route}"),
            );
        }
        assert_eq!(server.terminate(), Some(0));
    }
    // A JWT of the write role, and one signed with the Desktop admin token as
    // the secret: neither is a Desktop credential either.
    let server = Running::start(&root, &["--memory"], &[]);
    for (name, token) in [
        ("writer jwt", jwt(SECRET, "writer")),
        ("jwt signed with the admin token", jwt(ADMIN, "writer")),
    ] {
        for (method, route) in [("GET", "/api/v1/status"), ("GET", "/api/v1/snapshot")] {
            desktop_refusal(
                &server.bearer(method, route, &token),
                &format!("{name}, {method} {route}"),
            );
        }
    }
    assert_eq!(server.terminate(), Some(0));
}

#[cfg(feature = "embedded-memory")]
#[test]
fn the_memory_owner_keeps_its_loopback_host_guard() {
    let root = scratch("host");
    install_seed(&root);
    let server = Running::start(&root, &["--memory"], &[]);
    let token = format!("Bearer {}", jwt(SECRET, "reader"));
    let reply = server.request(
        "GET",
        "/api/list",
        &[("Host", "memory.example.org"), ("Authorization", &token)],
        None,
    );
    assert_eq!(reply.status, 403);
    assert!(
        reply.body.contains("non-loopback Host header rejected"),
        "{}",
        reply.body
    );
    assert_eq!(server.terminate(), Some(0));
}

// ---------------------------------------------------------------------------
// review I1: Brain's sync client against the mount
// ---------------------------------------------------------------------------

/// `symbrain memory sync --remote <mount> --token <JWT>` in a fresh root;
/// (exit code, stdout, stderr).
#[cfg(feature = "embedded-memory")]
fn sync_from(
    client_root: &Path,
    port: u16,
    token: &str,
    extra: &[&str],
) -> (Option<i32>, String, String) {
    let remote = format!("http://127.0.0.1:{port}");
    let mut args = vec!["memory", "sync", "--remote", &remote, "--token", token];
    args.extend_from_slice(extra);
    let output = std::process::Command::new(symbrain())
        .env_clear()
        .env("HOME", client_root.join("home"))
        .env("XDG_CONFIG_HOME", client_root.join("cfg"))
        .env("XDG_DATA_HOME", client_root.join("data"))
        .env("XDG_CACHE_HOME", client_root.join("cache"))
        .env("PATH", "/usr/bin:/bin")
        .env("TZ", "UTC")
        .env("SYMMEMORY_OLLAMA_URL", "http://127.0.0.1:1/api/embeddings")
        .current_dir(client_root)
        .args(&args)
        .output()
        .unwrap();
    (
        output.status.code(),
        String::from_utf8_lossy(&output.stdout).into_owned(),
        String::from_utf8_lossy(&output.stderr).into_owned(),
    )
}

#[cfg(feature = "embedded-memory")]
fn counter(report: &str, label: &str) -> u32 {
    report
        .lines()
        .find_map(|line| line.strip_prefix(label))
        .unwrap_or_else(|| panic!("no {label:?} in {report}"))
        .trim()
        .parse()
        .unwrap()
}

#[cfg(feature = "embedded-memory")]
#[test]
fn brains_sync_client_syncs_against_the_mount_which_has_no_public_status() {
    // Review I1: the sync client calls the three authenticated sync routes only
    // (never `/api/status`), so requiring authentication on status leaves
    // `symbrain memory sync --remote <symdesk serve --memory>` working.
    let writer = jwt(SECRET, "writer");
    // Pull: a seeded server into an empty client.
    let server_root = scratch("sync-pull-server");
    install_seed(&server_root);
    let server = Running::start(&server_root, &["--memory"], &[]);
    let client_root = scratch("sync-pull-client");
    let (code, stdout, stderr) = sync_from(&client_root, server.port, &writer, &["--pull"]);
    assert_eq!(code, Some(0), "{stdout}{stderr}");
    assert!(counter(&stdout, "Pulled memories:") > 0, "{stdout}");
    assert!(memory_db(&client_root).exists());
    // Push: a seeded client into an empty server.
    let push_server_root = scratch("sync-push-server");
    let push_server = Running::start(&push_server_root, &["--memory"], &[]);
    let push_client_root = scratch("sync-push-client");
    install_seed(&push_client_root);
    let (code, stdout, stderr) =
        sync_from(&push_client_root, push_server.port, &writer, &["--push"]);
    assert_eq!(code, Some(0), "{stdout}{stderr}");
    assert!(counter(&stdout, "Pushed memories:") > 0, "{stdout}");
    // The default run (pull and push) is the same client again.
    let (code, stdout, stderr) = sync_from(&client_root, server.port, &writer, &[]);
    assert_eq!(code, Some(0), "{stdout}{stderr}");
    // Which routes the servers answered: the sync ones, all 200, no status.
    for (running, label) in [(server, "pull"), (push_server, "push")] {
        let (code, log) = running.terminate_with_log();
        assert_eq!(code, Some(0), "{label}");
        let requests: Vec<&str> = log.lines().filter(|l| l.contains("HTTP request")).collect();
        assert!(!requests.is_empty(), "{label}: {log}");
        for line in &requests {
            assert!(line.contains("path=/api/sync/"), "{label}: {line}");
            assert!(line.contains("status=200"), "{label}: {line}");
        }
        assert!(!log.contains("/api/status"), "{label}: {log}");
    }
}

// ---------------------------------------------------------------------------
// review M4: routing is exact; no confusion reaches the other side
// ---------------------------------------------------------------------------

/// Paths that are none of the 13 memory routes but look like one: prefix
/// extensions and subpaths, case variants, percent-encoding, separators.
#[cfg(feature = "embedded-memory")]
const LOOKALIKES: &[&str] = &[
    "/api/statusx",
    "/api/status/",
    "/api/status;x",
    "/api/statu",
    "/API/STATUS",
    "/api/STATUS",
    "/Api/Stats",
    "/api/%73tatus",
    "/api/status%2F",
    "/api/status%00",
    "/api/sync%2Fchanges",
    "/api/stats/x",
    "/api/list/",
    "/api/get.json",
    "/api/memory",
    "/api/memory/stats",
    "/api/sync",
    "/api/sync/",
    "/api/sync/changesx",
    "/api/token/revoke/",
    "/api/%2e%2e/api/stats",
    "/api/v1/%2e%2e/stats",
    "/memory/api/stats",
];

/// Dot-segment and double-slash spellings of a memory route. The server's
/// router cleans them with a redirect (recorded behaviour) and sends nothing
/// else; the cleaned path then enters through the gate like any request.
#[cfg(feature = "embedded-memory")]
const CLEANED: &[(&str, &str)] = &[
    ("/api/./status", "/api/status"),
    ("/api/v1/../status", "/api/status"),
    ("/api/sync/../stats", "/api/stats"),
    ("//api/stats", "/api/stats"),
    ("/api//stats", "/api/stats"),
];

/// What only the memory owner says.
#[cfg(feature = "embedded-memory")]
fn is_memory_answer(reply: &Reply) -> bool {
    reply.body.contains(r#""code":"#) || reply.body.contains("symaira-memory")
}

#[cfg(feature = "embedded-memory")]
fn comparable(reply: &Reply) -> (u16, String, Vec<(String, String)>) {
    (
        reply.status,
        reply.body.clone(),
        reply.headers_without_date(),
    )
}

#[cfg(feature = "embedded-memory")]
#[test]
fn lookalike_paths_never_reach_the_memory_owner() {
    let root = scratch("routing-lookalike");
    install_seed(&root);
    let server = Running::start(&root, &["--memory"], &[]);
    let reader = format!("Bearer {}", jwt(SECRET, "reader"));
    let writer = format!("Bearer {}", jwt(SECRET, "writer"));
    let admin = format!("Bearer {ADMIN}");
    let credentials: [(&str, Vec<(&str, &str)>); 4] = [
        ("anonymous", vec![]),
        ("memory reader", vec![("Authorization", &reader)]),
        ("memory writer", vec![("Authorization", &writer)]),
        ("desktop admin", vec![("Authorization", &admin)]),
    ];
    for (who, headers) in &credentials {
        // The control: the server's own answer for a path no module owns.
        let control = server.request("GET", "/api/not-a-memory-route", headers, None);
        assert_eq!(control.status, 404);
        for path in LOOKALIKES {
            for method in ["GET", "POST", "DELETE"] {
                let body = (method == "POST").then_some("{}");
                let reply = server.request(method, path, headers, body);
                assert!(
                    !is_memory_answer(&reply),
                    "{who}: {method} {path} reached the memory owner: {} {}",
                    reply.status,
                    reply.body
                );
                if method == "GET" {
                    assert_eq!(
                        comparable(&reply),
                        comparable(&control),
                        "{who}: GET {path} is not the ordinary not-found"
                    );
                }
            }
        }
        for (spelling, cleaned) in CLEANED {
            let reply = server.request("GET", spelling, headers, None);
            assert_eq!(reply.status, 307, "{who}: {spelling}: {}", reply.body);
            assert_eq!(
                reply.header("location"),
                Some(*cleaned),
                "{who}: {spelling}"
            );
            assert!(
                !is_memory_answer(&reply),
                "{who}: {spelling}: {}",
                reply.body
            );
        }
    }
    // The cleaned path is an ordinary request again: still authenticated.
    for (_, cleaned) in CLEANED {
        let anonymous = server.request("GET", cleaned, &[], None);
        assert_eq!(anonymous.status, 401, "{cleaned}: {}", anonymous.body);
        assert!(is_memory_answer(&anonymous));
    }
    // Only the exact path is the module's; a query string does not change that.
    let status = server.request("GET", "/api/status?x=1&y=/api/stats", &[], None);
    assert_eq!(status.status, 401);
    assert_eq!(server.terminate(), Some(0));
}

#[cfg(feature = "embedded-memory")]
#[test]
fn head_never_returns_data_or_skips_authentication() {
    let root = scratch("routing-head");
    install_seed(&root);
    let server = Running::start(&root, &["--memory"], &[]);
    let admin = format!("Bearer {ADMIN}");
    // Anonymous HEAD on every route: the owner's 401, no body (and so no data).
    for route in MEMORY_ROUTES {
        let reply = server.request("HEAD", route, &[], None);
        assert_eq!(reply.status, 401, "HEAD {route}");
        assert!(reply.body.is_empty(), "HEAD {route}: {}", reply.body);
        assert!(reply.header("www-authenticate").is_none(), "HEAD {route}");
    }
    // A Desktop credential is no memory credential on HEAD either.
    for route in ["/api/list", "/api/set", "/api/status"] {
        let reply = server.request("HEAD", route, &[("Authorization", &admin)], None);
        assert_eq!(reply.status, 401, "HEAD {route} with the admin token");
        assert!(reply.body.is_empty());
        assert!(reply.header("www-authenticate").is_none());
    }
    // And HEAD on Desktop's routes stays Desktop's.
    let desktop = server.request("HEAD", "/api/v1/status", &[], None);
    assert_eq!(desktop.status, 401);
    assert_eq!(desktop.header("www-authenticate"), Some("Bearer"));
    assert_eq!(server.terminate(), Some(0));
}

/// The rows of the memory database (ids and contents), for "nothing written".
#[cfg(feature = "embedded-memory")]
fn memory_rows(root: &Path) -> Vec<String> {
    let connection = rusqlite::Connection::open_with_flags(
        memory_db(root),
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .unwrap();
    let mut statement = connection
        .prepare("SELECT id || ' ' || content FROM memories ORDER BY id")
        .unwrap();
    statement
        .query_map([], |row| row.get::<_, String>(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap()
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_method_never_becomes_another_through_head_options_or_override_headers() {
    let root = scratch("routing-methods");
    install_seed(&root);
    let before = {
        let reference = scratch("routing-methods-reference");
        install_seed(&reference);
        memory_rows(&reference)
    };
    assert!(!before.is_empty());
    let server = Running::start(&root, &["--memory"], &[]);
    let reader = format!("Bearer {}", jwt(SECRET, "reader"));
    let writer = format!("Bearer {}", jwt(SECRET, "writer"));
    let id = {
        let listed = server.request("GET", "/api/list", &[("Authorization", &reader)], None);
        assert_eq!(listed.status, 200, "{}", listed.body);
        let pattern =
            regex::Regex::new("[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
                .unwrap();
        pattern
            .find(&listed.body)
            .expect("a seeded id")
            .as_str()
            .to_owned()
    };
    // HEAD on the write routes: the role check and the method check still run.
    let reply = server.request("HEAD", "/api/set", &[("Authorization", &reader)], None);
    assert_eq!(reply.status, 403, "a reader's HEAD on /api/set");
    let reply = server.request("HEAD", "/api/set", &[("Authorization", &writer)], None);
    assert_eq!(reply.status, 405, "a writer's HEAD on /api/set");
    let delete = format!("/api/delete?id={id}");
    let reply = server.request("HEAD", &delete, &[("Authorization", &writer)], None);
    assert_eq!(reply.status, 405, "a writer's HEAD on /api/delete");
    // OPTIONS: Brain's preflight answer, nothing in the body, no credential
    // honoured as a method; a foreign origin is refused.
    let reply = server.request("OPTIONS", &delete, &[("Authorization", &writer)], None);
    assert_eq!((reply.status, reply.body.as_str()), (200, ""));
    let reply = server.request(
        "OPTIONS",
        "/api/list",
        &[("Origin", "https://evil.example")],
        None,
    );
    assert_eq!(reply.status, 403);
    // Override headers are never read: the request is what its method line
    // says (the owner's own method table decides, never the header).
    for header in [
        "X-HTTP-Method-Override",
        "X-HTTP-Method",
        "X-Method-Override",
    ] {
        for (method, target, wanted, body, status) in [
            ("GET", delete.as_str(), "DELETE", None, 405),
            (
                "GET",
                "/api/set",
                "POST",
                Some(r#"{"content":"x","scope":"global"}"#),
                405,
            ),
            (
                "GET",
                "/api/search",
                "POST",
                Some(r#"{"query":"alice"}"#),
                405,
            ),
            ("POST", "/api/list", "DELETE", Some("{}"), 200),
        ] {
            let reply = server.request(
                method,
                target,
                &[("Authorization", &writer), (header, wanted)],
                body,
            );
            assert_eq!(
                reply.status, status,
                "{header}: {wanted} on {method} {target}: {}",
                reply.body
            );
        }
    }
    // Desktop's side: a GET with a PUT override writes nothing to the vault.
    let reply = server.request(
        "GET",
        "/api/v1/files?path=override.md",
        &[
            ("Authorization", &format!("Bearer {ADMIN}")),
            ("X-HTTP-Method-Override", "PUT"),
        ],
        Some("# written?"),
    );
    assert_ne!(reply.status, 200, "{}", reply.body);
    assert!(!root.join("vault/override.md").exists());
    assert_eq!(server.terminate(), Some(0));
    assert_eq!(memory_rows(&root), before, "nothing was written or deleted");
}

// ---------------------------------------------------------------------------
// decision D6: loopback only
// ---------------------------------------------------------------------------

/// Runs `symdesk serve ...` that must exit by itself within a bounded time:
/// (exit code, stderr). A server that started instead of refusing is killed and
/// reported as such, so a missing refusal fails instead of hanging the suite.
fn exits(root: &Path, args: &[&str], envs: &[(&str, &str)]) -> (Option<i32>, String) {
    let vault = root.join("vault");
    let mut all = vec![
        "serve",
        "--vault",
        vault.to_str().unwrap(),
        "--token",
        ADMIN,
    ];
    all.extend_from_slice(args);
    let mut command = command(root, &all);
    for (key, value) in envs {
        command.env(key, value);
    }
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stderr = child.stderr.take().unwrap();
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        text
    });
    let deadline = std::time::Instant::now() + Duration::from_secs(30);
    let code = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status.code();
        }
        if std::time::Instant::now() > deadline {
            let _ = child.kill();
            let _ = child.wait();
            let text = reader.join().unwrap();
            panic!("{args:?} {envs:?}: the server started instead of refusing: {text}");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    (code, reader.join().unwrap())
}

/// A refused start: exit 1, the refusal on stderr, and no state created.
fn refused(root: &Path, args: &[&str], envs: &[(&str, &str)], needle: &str) {
    let (code, stderr) = exits(root, args, envs);
    assert_eq!(code, Some(1), "{args:?} {envs:?}: {stderr}");
    assert!(stderr.contains(needle), "{args:?} {envs:?}: {stderr}");
    assert!(!stderr.contains("LISTENING"), "{args:?}: {stderr}");
    assert!(
        !memory_db(root).exists(),
        "{args:?}: a database was created"
    );
    assert!(
        !jwt_secret_file(root).exists(),
        "{args:?}: a signing secret was created"
    );
}

#[test]
fn a_non_loopback_listener_is_refused_before_anything_is_created() {
    let needle = "needs a loopback listener";
    for listen in ["0.0.0.0:0", ":0", "[::]:0"] {
        let root = scratch("bind-flag");
        refused(&root, &["--memory", "--listen", listen], &[], needle);
    }
    // The same through the environment, and through the Home Assistant option.
    let root = scratch("bind-env");
    refused(
        &root,
        &["--listen", "0.0.0.0:0"],
        &[("SYMDESK_SERVE_MEMORY", "1")],
        needle,
    );
    let root = scratch("bind-ha");
    let options = root.join("options.json");
    std::fs::write(&options, r#"{"memory_enabled":true,"listen":"0.0.0.0:0"}"#).unwrap();
    let option_argument = format!("--internal-ha-options={}", options.display());
    refused(&root, &[&option_argument], &[], needle);
    // `--memory=true` spelled out, and a wildcard that only the bind resolves.
    let root = scratch("bind-true");
    refused(
        &root,
        &["--memory=true", "--listen", "0.0.0.0:0"],
        &[],
        needle,
    );
}

#[test]
fn tls_is_refused_with_the_memory_module() {
    let root = scratch("tls");
    refused(
        &root,
        &[
            "--memory",
            "--tls-cert",
            "/nonexistent/cert.pem",
            "--tls-key",
            "/nonexistent/key.pem",
        ],
        &[],
        "not served over TLS",
    );
}

#[test]
fn a_single_tls_field_is_refused_before_anything_is_created() {
    // Review M1: either field alone means TLS, so the memory module refuses it
    // before the store and the signing secret exist (not only at the bind).
    for (label, args) in [
        ("tls-key-only", ["--tls-key", "/nonexistent/key.pem"]),
        ("tls-cert-only", ["--tls-cert", "/nonexistent/cert.pem"]),
    ] {
        let root = scratch(label);
        refused(
            &root,
            &["--memory", args[0], args[1]],
            &[],
            "not served over TLS",
        );
        // The same through the environment, which asks for the module too.
        let root = scratch(label);
        refused(
            &root,
            &[args[0], args[1]],
            &[("SYMDESK_SERVE_MEMORY", "true")],
            "not served over TLS",
        );
    }
}

#[test]
fn a_non_loopback_listener_without_the_module_is_unchanged() {
    // The control of the refusal above: the same address without the module
    // starts as before, and the memory paths are the ordinary not-found.
    let root = scratch("wildcard-off");
    let server = Running::start(&root, &["--listen", "0.0.0.0:0"], &[]);
    assert_eq!(server.request("GET", "/healthz", &[], None).status, 200);
    assert_eq!(server.request("GET", "/api/status", &[], None).status, 404);
    assert_eq!(server.terminate(), Some(0));
}

#[cfg(not(feature = "embedded-memory"))]
#[test]
fn requesting_memory_without_the_feature_refuses_startup_without_writing_state() {
    let root = scratch("missing-memory-feature");
    let file = root.join("options.json");
    std::fs::write(&file, r#"{"memory_enabled":true}"#).unwrap();
    let option = format!("--internal-ha-options={}", file.display());
    let needle = "this build has no embedded memory; --memory is not available";
    refused(&root, &["--memory", "--listen", "127.0.0.1:0"], &[], needle);
    refused(
        &root,
        &["--listen", "127.0.0.1:0"],
        &[("SYMDESK_SERVE_MEMORY", "1")],
        needle,
    );
    refused(&root, &[&option, "--listen", "127.0.0.1:0"], &[], needle);
}

#[cfg(feature = "embedded-memory")]
#[test]
fn a_loopback_name_and_an_ipv6_loopback_are_accepted() {
    for (listen, name) in [("localhost:0", "localhost"), ("[::1]:0", "[::1]")] {
        let root = scratch("loopback-names");
        install_seed(&root);
        let server = Running::start(&root, &["--memory", "--listen", listen], &[]);
        // `localhost` may be bound on either family: connect by name.
        let mut stream = TcpStream::connect(format!("{name}:{}", server.port)).unwrap();
        stream
            .write_all(
                format!(
                    "GET /api/status HTTP/1.1\r\nHost: {name}:{}\r\nAuthorization: Bearer {}\r\nConnection: close\r\n\r\n",
                    server.port,
                    jwt(SECRET, "reader")
                )
                .as_bytes(),
            )
            .unwrap();
        let mut wire = String::new();
        let _ = stream.read_to_string(&mut wire);
        assert!(wire.starts_with("HTTP/1.1 200"), "{listen}: {wire}");
        assert!(wire.contains("symaira-memory"), "{listen}: {wire}");
        assert_eq!(server.terminate(), Some(0));
    }
}

#[test]
fn a_malformed_switch_is_an_error_never_off() {
    let root = scratch("bad-switch");
    for (args, envs, needle) in [
        (vec!["--memory=maybe"], vec![], "strconv.ParseBool"),
        (
            vec![],
            vec![("SYMDESK_SERVE_MEMORY", "sometimes")],
            "invalid SYMDESK_SERVE_MEMORY",
        ),
    ] {
        let (code, stderr) = exits(&root, &args, &envs);
        assert_eq!(code, Some(1), "{args:?}: {stderr}");
        assert!(stderr.contains(needle), "{args:?}: {stderr}");
    }
}
