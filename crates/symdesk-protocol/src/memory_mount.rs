//! Opt-in mount of Brain's memory HTTP API in front of the self-host server
//! (plan P8, `docs/one-core/k4-server.md`).
//!
//! * **Off by default.** Without [`PreparedServer::with_memory`] the router is
//!   the unchanged recorded one: no gate, no route, no byte of difference.
//! * **Exactly the memory routes.** The gate answers the paths of
//!   `symbrain_memory::http::is_memory_route` (the 13 `/api/...` sync paths,
//!   which do not overlap with `/api/v1/*`, `/healthz` or `/s/{token}`) and
//!   forwards every other request to the Desktop router untouched. It sits in
//!   front of Desktop's own layers, so `authenticate` never sees a memory
//!   request and the memory owner never sees a Desktop one.
//! * **Two authenticators, no shared credential.** A memory request is
//!   authenticated by the memory owner's own JWT layer (its signing secret and
//!   the `profiles` roles), exactly as in `symbrain memory serve`. Desktop's
//!   admin, worker and named-user bearer tokens are not JWTs and are refused
//!   there; a memory JWT is no Desktop credential and is refused by
//!   `authenticate` on `/api/v1/*`.
//! * **No public memory route.** `symbrain memory serve` answers `GET
//!   /api/status` without credentials; the mount does not add an
//!   unauthenticated endpoint to the self-host server (repository rule), so it
//!   switches that one route to the memory owner's own authentication
//!   ([`MemoryServer::require_status_authentication`]). Everything else about
//!   the route is Brain's.
//! * **Bounded like Brain.** `symbrain memory serve` drops a new connection
//!   while 128 are being served. The mount allows at most
//!   [`MAX_CONCURRENT_REQUESTS`] memory requests in flight and drops the
//!   connection of the next one without a byte ([`DropConnection`]), so the
//!   memory API cannot take more of the shared listener than it could of its
//!   own. The unit is the request (the mount sees requests, not accepts).
//! * **Loopback only (decision D6).** The first cut serves memory on a
//!   loopback listener only, without TLS ([`check_bind`]). The memory owner
//!   additionally answers a non-loopback `Host` with 403, so a reverse proxy
//!   on the same machine must send a loopback `Host`. A remote (LAN/VPN/TLS)
//!   mode is a separate, reviewed step.

use std::{
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Arc,
};

use axum::{
    Router,
    body::Body,
    extract::{ConnectInfo, Request, State},
    middleware::{self, Next},
    response::Response,
};
use symbrain_memory::http::{Server as MemoryServer, is_memory_route};
use tokio::sync::Semaphore;

use crate::PreparedServer;

/// Brain's `serve_until` bound: connections served at the same time.
pub(crate) const MAX_CONCURRENT_REQUESTS: usize = 128;

/// Marker extension of the gate's answer for a request over the bound: the
/// connection is closed without writing anything, as Brain drops the stream of
/// a connection over its cap.
#[derive(Clone, Copy, Debug)]
pub(crate) struct DropConnection;

struct Gate {
    server: Arc<MemoryServer>,
    permits: Arc<Semaphore>,
}

impl PreparedServer {
    /// Mounts the memory API (see the module documentation). `server` is the
    /// assembled owner (`symbrain_cli::memory_http_server`) around an open
    /// store; nothing is bound here. [`PreparedServer::serve`] refuses to start
    /// when the module is mounted and the listener is not loopback or the
    /// listener is TLS.
    #[must_use]
    pub fn with_memory(mut self, server: Arc<MemoryServer>) -> Self {
        self.memory = Some(server);
        self
    }
}

/// The D6 rule: the memory module serves a loopback listener without TLS only.
///
/// `actual` is the address the listener really bound (not the configured
/// text), so `localhost`, `:8787` and `0.0.0.0:8787` are judged by what they
/// resolved to.
///
/// # Errors
/// A message naming the refused configuration and the supported one.
pub(crate) fn check_bind(actual: SocketAddr, tls: bool) -> Result<(), String> {
    if !actual.ip().is_loopback() {
        return Err(format!(
            "the memory module is not served on {actual}: it needs a loopback listener \
             (for example 127.0.0.1:8787) and a reverse proxy or tunnel on this machine; \
             remote and LAN access is not part of this release"
        ));
    }
    if tls {
        return Err(
            "the memory module is not served over TLS in this release: run without \
             --tls-cert/--tls-key on a loopback listener"
                .to_owned(),
        );
    }
    Ok(())
}

/// The D6 rule applied to the configured listen address, before any state is
/// created: `Ok` when every address `listen` resolves to is loopback and TLS is
/// off. An address that does not resolve is left to the real bind, which names
/// the failure; [`check_bind`] judges what the listener actually bound.
///
/// # Errors
/// The refusal message of [`check_bind`] for the first offending address.
pub fn check_memory_listen(listen: &str, tls: bool) -> Result<(), String> {
    use std::net::ToSocketAddrs;
    let (host, port) = listen
        .rfind(':')
        .map_or(("", ""), |colon| (&listen[..colon], &listen[colon + 1..]));
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let port: u16 = port.parse().unwrap_or(0);
    let addresses: Vec<SocketAddr> = if listen.contains(':') && host.is_empty() {
        // `:8787` is every interface.
        vec![SocketAddr::from((std::net::Ipv6Addr::UNSPECIFIED, port))]
    } else {
        (host, port)
            .to_socket_addrs()
            .map(Iterator::collect)
            .unwrap_or_default()
    };
    for address in &addresses {
        check_bind(*address, tls)?;
    }
    if addresses.is_empty() && tls {
        check_bind(SocketAddr::from((Ipv4Addr::LOCALHOST, port)), tls)?;
    }
    Ok(())
}

/// `router` with the memory gate in front of it.
pub(crate) fn mount(router: Router, server: Arc<MemoryServer>, port: u16) -> Router {
    mount_bounded(
        router,
        server,
        port,
        Arc::new(Semaphore::new(MAX_CONCURRENT_REQUESTS)),
    )
}

/// [`mount`] with the in-flight bound supplied (tests use a small one).
pub(crate) fn mount_bounded(
    router: Router,
    server: Arc<MemoryServer>,
    port: u16,
    permits: Arc<Semaphore>,
) -> Router {
    server.set_listener_port(port);
    server.require_status_authentication();
    let app = tower::ServiceBuilder::new()
        .layer(middleware::from_fn_with_state(
            Arc::new(Gate { server, permits }),
            gate,
        ))
        .service(router);
    Router::new().fallback_service(app)
}

async fn gate(State(gate): State<Arc<Gate>>, request: Request, next: Next) -> Response {
    if !is_memory_route(request.uri().path()) {
        return next.run(request).await;
    }
    // Held until the reply is built (body reads included, up to the owner's
    // own 30 s limit).
    let Ok(_permit) = gate.permits.try_acquire() else {
        let mut shed = Response::new(Body::empty());
        shed.extensions_mut().insert(DropConnection);
        return shed;
    };
    let server = Arc::clone(&gate.server);
    // Always present: the server is built with connect info. The key is only
    // the memory owner's rate-limit bucket.
    let peer = request
        .extensions()
        .get::<ConnectInfo<SocketAddr>>()
        .map_or(IpAddr::V4(Ipv4Addr::LOCALHOST), |info| info.0.ip());
    server.handle(request, peer).await.map(Body::new)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    fn address(text: &str) -> SocketAddr {
        text.parse().expect("socket address")
    }

    #[test]
    fn loopback_without_tls_is_the_only_accepted_binding() {
        for text in ["127.0.0.1:8787", "127.0.0.2:1", "[::1]:8787"] {
            assert_eq!(check_bind(address(text), false), Ok(()), "{text}");
        }
        for text in [
            "0.0.0.0:8787",
            "[::]:8787",
            "192.168.1.20:8787",
            "10.0.0.5:1",
            "[::ffff:127.0.0.1]:8787",
            "[fe80::1]:8787",
        ] {
            let error = check_bind(address(text), false).unwrap_err();
            assert!(
                error.contains("needs a loopback listener"),
                "{text}: {error}"
            );
            assert!(
                check_bind(address(text), true)
                    .unwrap_err()
                    .contains("needs a loopback listener"),
                "{text}: the address rule comes first"
            );
        }
    }

    #[test]
    fn the_configured_listen_address_is_judged_before_anything_is_created() {
        for listen in [
            "127.0.0.1:8787",
            "[::1]:8787",
            "localhost:8787",
            "127.0.0.1:0",
        ] {
            assert_eq!(check_memory_listen(listen, false), Ok(()), "{listen}");
        }
        for listen in ["0.0.0.0:8787", ":8787", "[::]:8787", "192.168.1.20:8787"] {
            let error = check_memory_listen(listen, false).unwrap_err();
            assert!(
                error.contains("needs a loopback listener"),
                "{listen}: {error}"
            );
        }
        // An address that does not resolve is the bind's to report.
        assert_eq!(
            check_memory_listen("no-such-host.invalid:8787", false),
            Ok(())
        );
        let error = check_memory_listen("127.0.0.1:8787", true).unwrap_err();
        assert!(error.contains("not served over TLS"), "{error}");
    }

    #[test]
    fn tls_is_refused_even_on_loopback() {
        let error = check_bind(address("127.0.0.1:8787"), true).unwrap_err();
        assert!(error.contains("not served over TLS"), "{error}");
    }

    const SECRET: &[u8] = b"p8-bound-test-secret";

    fn hmac(key: &[u8], message: &[u8]) -> [u8; 32] {
        use sha2::{Digest, Sha256};
        let mut block = [0_u8; 64];
        block[..key.len()].copy_from_slice(key);
        let mut inner = Sha256::new();
        inner.update(block.map(|b| b ^ 0x36));
        inner.update(message);
        let mut outer = Sha256::new();
        outer.update(block.map(|b| b ^ 0x5c));
        outer.update(inner.finalize());
        outer.finalize().into()
    }

    /// A memory JWT as the owner accepts it (HS256, issuer `symaira-memory`).
    fn jwt(sub: &str) -> String {
        use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD};
        let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
        let payload = URL_SAFE_NO_PAD.encode(format!(
            r#"{{"jti":"jti-{sub}","iss":"symaira-memory","sub":"{sub}","iat":0,"exp":{}}}"#,
            u64::MAX / 4
        ));
        let signature =
            URL_SAFE_NO_PAD.encode(hmac(SECRET, format!("{header}.{payload}").as_bytes()));
        format!("{header}.{payload}.{signature}")
    }

    /// Writes `request`, then reads until EOF (or a reset) for at most 10 s.
    async fn exchange(port: u16, request: &str) -> Vec<u8> {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let mut stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        let _ = stream.write_all(request.as_bytes()).await;
        let mut wire = Vec::new();
        let _ = tokio::time::timeout(Duration::from_secs(10), stream.read_to_end(&mut wire)).await;
        wire
    }

    #[test]
    fn the_bound_is_brains() {
        assert_eq!(MAX_CONCURRENT_REQUESTS, 128);
    }

    /// Plan P8 review I2: `symbrain memory serve` drops a connection while 128
    /// are served; the mount keeps that bound for the memory routes. One held
    /// request (an authenticated body that never arrives) fills a bound of one:
    /// the next memory request gets no byte, a Desktop route is still served,
    /// and the permit comes back when the held request ends.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_memory_request_over_the_bound_is_dropped_without_a_byte() {
        use symbrain_memory::{EmbeddingGenerator, Store, http::Options};
        use tokio::io::AsyncWriteExt;
        let memory = Arc::new(
            MemoryServer::new(
                Arc::new(Store::open_in_memory().unwrap()),
                SECRET.to_vec(),
                EmbeddingGenerator::new("http://127.0.0.1:1", "test-model"),
                Options::default(),
            )
            .unwrap(),
        );
        let permits = Arc::new(Semaphore::new(1));
        let desktop = Router::new().route("/healthz", axum::routing::get(|| async { "ok" }));
        let app = mount_bounded(desktop, memory, 0, Arc::clone(&permits));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (stop, stopped) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(crate::serve(
            listener,
            app,
            async {
                let _ = stopped.await;
            },
            None,
        ));
        let token = jwt("reader");
        let get = |path: &str| {
            format!(
                "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nConnection: close\r\n\r\n"
            )
        };

        // The held request: authenticated, announces a body, sends none.
        let mut held = tokio::net::TcpStream::connect(("127.0.0.1", port))
            .await
            .unwrap();
        held.write_all(
            format!(
                "POST /api/search HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n"
            )
            .as_bytes(),
        )
        .await
        .unwrap();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while permits.available_permits() != 0 {
            assert!(
                tokio::time::Instant::now() < deadline,
                "the held request never took its permit"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }

        let shed = exchange(port, &get("/api/stats")).await;
        assert!(
            shed.is_empty(),
            "over the bound: {}",
            String::from_utf8_lossy(&shed)
        );
        let desktop_reply = exchange(port, &get("/healthz")).await;
        assert!(
            String::from_utf8_lossy(&desktop_reply).starts_with("HTTP/1.1 200"),
            "a Desktop route is not bounded by the memory permits"
        );
        assert_eq!(permits.available_permits(), 0, "shedding took no permit");

        drop(held);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        while permits.available_permits() != 1 {
            assert!(
                tokio::time::Instant::now() < deadline,
                "the permit did not come back"
            );
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let served = exchange(port, &get("/api/stats")).await;
        assert!(
            String::from_utf8_lossy(&served).starts_with("HTTP/1.1 200"),
            "{}",
            String::from_utf8_lossy(&served)
        );
        let _ = stop.send(());
        server.await.unwrap().unwrap();
    }
}
