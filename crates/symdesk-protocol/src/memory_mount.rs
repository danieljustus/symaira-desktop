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

use crate::PreparedServer;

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
    server.set_listener_port(port);
    let app = tower::ServiceBuilder::new()
        .layer(middleware::from_fn_with_state(server, gate))
        .service(router);
    Router::new().fallback_service(app)
}

async fn gate(State(server): State<Arc<MemoryServer>>, request: Request, next: Next) -> Response {
    if !is_memory_route(request.uri().path()) {
        return next.run(request).await;
    }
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
}
