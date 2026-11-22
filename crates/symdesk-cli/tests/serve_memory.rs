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
//! * decision D6: a non-loopback or TLS listener is refused before anything is
//!   created, whichever of flag, environment or Home Assistant option asked.
//!
//! The wire differential against `symbrain memory serve` is
//! `memory_serve_differential.rs`.
#[path = "support/memory_serve.rs"]
mod harness;
use harness::*;

use std::{
    io::{Read, Write},
    net::TcpStream,
    path::Path,
    process::Stdio,
    time::Duration,
};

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

// ---------------------------------------------------------------------------
// module on
// ---------------------------------------------------------------------------

#[test]
fn module_on_answers_the_memory_routes_with_the_memory_owners_own_authentication() {
    let root = scratch("on");
    install_seed(&root);
    let server = Running::start(&root, &["--memory"], &[]);
    // Public status: Brain's own, not Desktop's.
    let status = server.request("GET", "/api/status", &[], None);
    assert_eq!(status.status, 200);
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
        for route in MEMORY_ROUTES
            .iter()
            .filter(|route| **route != "/api/status")
        {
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
fn a_non_loopback_listener_without_the_module_is_unchanged() {
    // The control of the refusal above: the same address without the module
    // starts as before, and the memory paths are the ordinary not-found.
    let root = scratch("wildcard-off");
    let server = Running::start(&root, &["--listen", "0.0.0.0:0"], &[]);
    assert_eq!(server.request("GET", "/healthz", &[], None).status, 200);
    assert_eq!(server.request("GET", "/api/status", &[], None).status, 404);
    assert_eq!(server.terminate(), Some(0));
}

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
                    "GET /api/status HTTP/1.1\r\nHost: {name}:{}\r\nConnection: close\r\n\r\n",
                    server.port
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
