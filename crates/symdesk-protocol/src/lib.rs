#![deny(unsafe_code)]

//! Compatibility-focused HTTP adapter for the representative SymDesk API.
//!
//! The adapter deliberately owns the public wire contract instead of exposing
//! Axum defaults: authentication, headers, path confinement, snapshots, and
//! file ranges are all tested at the HTTP boundary.

mod go_http;
mod go_json;
pub mod mcp_frame;
mod memory_mount;
#[cfg(unix)]
mod mime;
mod retrieval_embedding;
mod retrieval_query_expansion;
mod retrieval_search;
mod server_state;
mod snapshot_cache;
#[cfg(test)]
mod snapshot_cache_contracts;
mod tls;

pub use memory_mount::check_memory_listen;
pub use retrieval_embedding::{
    LocalEmbeddingError, embed_local_ollama, local_ollama_embeddings_endpoint,
};
pub use retrieval_query_expansion::expand_local_ollama_query;
pub(crate) use retrieval_search::hybrid_search_results_if_populated;
pub use retrieval_search::{go_search_snippet, hybrid_search_results};

use go_http::GoQuery;
use snapshot_cache::{RootIdentity, SnapshotCache, SnapshotPayload};

use std::{
    ffi::{OsStr, OsString},
    fmt::Write as _,
    fs,
    future::poll_fn,
    io::{self, Read, Seek, SeekFrom, Write},
    net::{IpAddr, SocketAddr},
    path::{Component, Path, PathBuf},
    pin::Pin,
    process::Stdio,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    task::{Context, Poll},
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use axum::{
    Router,
    body::{Body, Bytes, to_bytes},
    extract::{DefaultBodyLimit, Extension, Path as AxumPath, State},
    http::{HeaderMap, HeaderValue, Method, Request, StatusCode, Uri, header},
    middleware::{self, Next},
    response::Response,
    routing::{get, post},
};
use flate2::{Compression, write::GzEncoder};
use futures_core::Stream;
use http_body_util::BodyExt;
use httpdate::{fmt_http_date, parse_http_date};
use hyper::{body::Body as _, server::conn::http1::Builder as ConnectionBuilder};
use hyper_util::{
    client::legacy::{Client as HttpClient, connect::HttpConnector},
    rt::TokioExecutor,
    rt::{TokioIo, TokioTimer},
    service::TowerToHyperService,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use symdesk_index::{IndexedDocument, Sidecar, SourceRegistry};
use symdesk_vault::{Notebook, parse_bytes, parse_notebook, secure_path, walk_markdown_with};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};
use tokio::{
    io::{AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWriteExt},
    process::Command as TokioCommand,
    sync::mpsc,
};
use tower::{Service as _, ServiceExt as _};

const MAX_NOTE_BYTES: u64 = 8 << 20;
const MAX_SNAPSHOT_BYTES: u64 = 16 << 20;
const MAX_NOTEBOOK_FILE_BYTES: u64 = 64 << 20;
const MAX_SHARE_STORE_BYTES: u64 = 16 << 20;
const MAX_WORKER_LEASE_BODY_BYTES: usize = 64 << 10;
const MAX_WORKER_FAIL_BODY_BYTES: usize = 256 << 10;
const MAX_WORKER_COMPLETE_BODY_BYTES: usize = 24 << 20;
const MAX_COMMAND_BODY_BYTES: usize = (2 << 20) + 1;
const MAX_COMMAND_DRAIN_BYTES: usize = 256 << 10;
/// Go's `rstAvoidanceDelay`: how long a connection with an unread request body
/// stays half-closed after the response so the client can still read it.
const CONNECTION_LINGER: Duration = Duration::from_millis(500);
const CONNECTION_LINGER_MAX_BYTES: usize = 8 << 20;
const MAX_AI_TRANSFORM_BODY_BYTES: usize = 256 << 10;
const MAX_AI_ASK_BODY_BYTES: usize = 8 << 10;
const MAX_AI_CONTEXT_DOCS: usize = 8;
const MAX_COMMAND_OUTPUT_BYTES: usize = 32 << 20;
const MAX_COMMAND_STDERR_BYTES: usize = 1 << 20;
const MAX_UPLOAD_BYTES: u64 = 100 << 20;
const MAX_MULTIPART_REQUEST_BYTES: usize = (100 << 20) + (1 << 20);
const SNAPSHOT_NOTE_OVERHEAD_BYTES: u64 = 128;
const READ_TIMEOUT: Duration = Duration::from_secs(120);
const COMMAND_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const AI_PROVIDER_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const HTTP_WRITE_TIMEOUT: Duration = Duration::from_secs(5 * 60);
const HTTP_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(15);
const AI_PROVIDER_MAX_LINE_BYTES: usize = 4 << 20;
const HTTP_HEADER_READ_TIMEOUT: Duration = Duration::from_secs(10);
const HTTP_MAX_HEADER_BYTES: usize = 1 << 20;
const HTTP_MAX_HEADER_FIELDS: usize = 128;
const SNAPSHOT_TOO_LARGE: &str = "snapshot exceeds 16 MiB limit";
static PUT_TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug)]
pub struct HttpConfig {
    pub listen_address: String,
    pub vault_root: PathBuf,
    pub token: String,
    pub worker_token: Option<String>,
    pub version: String,
    /// Go `ServerConfig.TLSCert` / `TLSKey`; empty means not configured.
    pub tls_cert: String,
    pub tls_key: String,
}

struct AppState {
    vault_root: PathBuf,
    token: Arc<[u8]>,
    worker_token: Option<Arc<[u8]>>,
    version: String,
    auth_failures: Mutex<AuthThrottle>,
    snapshot_cache: SnapshotCache,
    job_retry: Mutex<()>,
    share_write: Mutex<()>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum AuthRole {
    Admin,
    Worker,
    User { name: String, roles: Vec<String> },
}

impl AuthRole {
    fn has_role(&self, expected: &str) -> bool {
        match self {
            Self::Admin => expected == "admin" || expected == "user",
            Self::Worker => expected == "worker",
            Self::User { roles, .. } => roles.iter().any(|role| role == expected),
        }
    }

    fn is_admin(&self) -> bool {
        self.has_role("admin")
    }

    fn is_named_user(&self) -> bool {
        matches!(self, Self::User { .. })
    }

    fn name(&self) -> Option<&str> {
        match self {
            Self::Admin => Some("admin"),
            Self::Worker => Some("worker"),
            Self::User { name, .. } => Some(name),
        }
    }
}

#[derive(Debug, Deserialize)]
struct StoredUser {
    #[serde(default)]
    name: String,
    #[serde(default)]
    token_hash: String,
    #[serde(default)]
    roles: Vec<String>,
}

#[derive(Debug, Deserialize)]
struct DocumentRule {
    path: String,
    #[serde(default)]
    owner: String,
    #[serde(default)]
    read_users: Vec<String>,
    #[serde(default)]
    read_groups: Vec<String>,
    #[serde(default)]
    write_users: Vec<String>,
    #[serde(default)]
    write_groups: Vec<String>,
}

#[derive(Debug, Deserialize)]
struct PermissionGroup {
    name: String,
    #[serde(default)]
    members: Vec<String>,
}

#[derive(Debug, Default)]
struct AuthThrottle {
    entries: std::collections::HashMap<String, AuthFailure>,
}

#[derive(Debug)]
struct AuthFailure {
    auth: FailureBucket,
    share: FailureBucket,
    ai: FailureBucket,
    last_seen: SystemTime,
}

#[derive(Debug)]
struct FailureBucket {
    count: u32,
    window_start: SystemTime,
    blocked_until: SystemTime,
}

const AUTH_WINDOW: Duration = Duration::from_secs(10);
const AUTH_BLOCK: Duration = Duration::from_secs(30);
const AUTH_MAX: u32 = 5;
const SHARE_WINDOW: Duration = Duration::from_secs(30);
const SHARE_BLOCK: Duration = Duration::from_secs(60);
const SHARE_MAX: u32 = 3;
const AI_WINDOW: Duration = Duration::from_secs(30);
const AI_BLOCK: Duration = Duration::from_secs(60);
const AI_MAX: u32 = 12;
const AUTH_MAX_ENTRIES: usize = 5_000;

#[derive(Debug, Deserialize)]
struct FileQuery {
    path: Option<String>,
}

#[derive(Debug, Deserialize)]
struct JobQuery {
    limit: Option<String>,
    offset: Option<String>,
}

#[derive(Debug, Deserialize)]
struct JobRetryQuery {
    id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct WorkerFailRequest {
    #[serde(default)]
    job_id: String,
    #[serde(default)]
    worker_id: String,
    #[serde(default)]
    error: String,
    #[serde(default)]
    retry: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct WorkerLeaseRequest {
    worker_id: Option<String>,
    capabilities: Option<Vec<String>>,
}

#[derive(Debug, Deserialize)]
struct WorkerCompleteRequest {
    #[serde(default, deserialize_with = "deserialize_null_string")]
    job_id: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    worker_id: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    text: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    engine: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    model: String,
}

#[derive(Debug, Serialize, Deserialize)]
struct JobRecord {
    #[serde(default)]
    id: String,
    #[serde(default)]
    schema_version: i64,
    #[serde(default)]
    status: String,
    #[serde(default)]
    source_path: String,
    #[serde(default)]
    original_name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    content_type: String,
    #[serde(default)]
    capability: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    worker_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    engine: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    model: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    note_path: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    error: String,
    #[serde(default = "go_zero_time")]
    created_at: String,
    #[serde(default = "go_zero_time")]
    updated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    lease_until: Option<String>,
}

#[derive(Serialize)]
struct JobPage {
    jobs: Vec<JobRecord>,
    total: usize,
    limit: usize,
    offset: usize,
}

#[derive(Debug, Serialize, Deserialize)]
struct Snapshot {
    generated_at: String,
    notes: Vec<SnapshotNote>,
}

#[derive(Debug, Serialize, Deserialize)]
struct SnapshotNote {
    path: String,
    content: String,
    modified_at: String,
}

#[derive(Debug, Serialize)]
struct WorkerSnapshot {
    notes: Vec<SnapshotNote>,
    generated_at: String,
}

#[derive(Debug)]
enum PathError {
    Invalid,
}

#[derive(Debug, PartialEq, Eq)]
enum RangeError {
    Invalid,
    NoOverlap,
}

/// A fully initialised server (Go `selfhost.NewServer`) that has not bound its
/// listener yet.
pub struct PreparedServer {
    listen_address: String,
    tls_cert: String,
    tls_key: String,
    app: Router,
    /// The opt-in memory module (`memory_mount`); `None` serves `app` as it is.
    memory: Option<Arc<symbrain_memory::http::Server>>,
}

/// Go `NewServer`: token validation, job store, permissions with the legacy
/// admin migration and the index refresh. Nothing is bound.
pub fn prepare(config: HttpConfig) -> Result<PreparedServer, String> {
    let root = fs::canonicalize(&config.vault_root)
        .map_err(|error| format!("resolve vault root: {error}"))?;
    if !root.is_dir() {
        return Err("vault root is not a directory".to_owned());
    }
    validate_tokens(&config.token, config.worker_token.as_deref())?;
    // Go's `NewServer` order: sidecar database, job store, permissions and the
    // legacy admin migration, share store, then the index refresh.
    server_state::create_job_store(&root)?;
    server_state::initialise_permissions(&root, &config.token)?;
    initialise_share_store(&root)?;
    refresh_server_index(&root)?;
    let listen_address = if config.listen_address.is_empty() {
        "127.0.0.1:8787".to_owned()
    } else {
        config.listen_address
    };
    let state = Arc::new(AppState {
        vault_root: root.clone(),
        token: Arc::from(config.token.into_bytes()),
        worker_token: config
            .worker_token
            .map(|token| Arc::from(token.into_bytes())),
        version: config.version,
        auth_failures: Mutex::new(AuthThrottle::default()),
        snapshot_cache: SnapshotCache::new(&root),
        job_retry: Mutex::new(()),
        share_write: Mutex::new(()),
    });
    Ok(PreparedServer {
        listen_address,
        tls_cert: config.tls_cert,
        tls_key: config.tls_key,
        app: router(state),
        memory: None,
    })
}

/// Go `net.Listen("tcp", addr)` address forms: `host:port` with an IP or a
/// resolvable name, and `:port` for every interface.
async fn bind_listener(address: &str) -> Result<tokio::net::TcpListener, String> {
    let go_error = |detail: String| format!("listen tcp {address}: {detail}");
    // Go's `net.SplitHostPort` and port lookup wording.
    let Some(colon) = address.rfind(':') else {
        return Err(format!(
            "listen tcp: address {address}: missing port in address"
        ));
    };
    let (host, port) = (&address[..colon], &address[colon + 1..]);
    if !host.starts_with('[') && host.contains(':') {
        return Err(format!(
            "listen tcp: address {address}: too many colons in address"
        ));
    }
    let port_number: u16 = if port.chars().all(|c| c.is_ascii_digit()) && !port.is_empty() {
        port.parse()
            .map_err(|_| format!("listen tcp: address {port}: invalid port"))?
    } else if port.is_empty() {
        0
    } else {
        return Err(format!("listen tcp: lookup tcp/{port}: unknown port"));
    };
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let target = if host.is_empty() {
        format!("[::]:{port_number}")
    } else if host.contains(':') {
        format!("[{host}]:{port_number}")
    } else {
        format!("{host}:{port_number}")
    };
    let mut candidates = tokio::net::lookup_host(target.as_str())
        .await
        .map_err(|_| format!("listen tcp: lookup {host}: no such host"))?;
    let socket_address = candidates
        .next()
        .ok_or_else(|| format!("listen tcp: lookup {host}: no such host"))?;
    tokio::net::TcpListener::bind(socket_address)
        .await
        .map_err(|error| match error.kind() {
            io::ErrorKind::AddrInUse => go_error("bind: address already in use".to_owned()),
            io::ErrorKind::PermissionDenied => go_error("bind: permission denied".to_owned()),
            io::ErrorKind::AddrNotAvailable => {
                go_error("bind: can't assign requested address".to_owned())
            }
            _ => go_error(error.to_string()),
        })
}

impl PreparedServer {
    /// Go `ListenAndServe` / `ListenAndServeTLS` followed by the signal-driven
    /// graceful stop.
    pub async fn serve(self) -> Result<(), String> {
        if self.tls_cert.is_empty() != self.tls_key.is_empty() {
            return Err("both TLS certificate and key are required".to_owned());
        }
        let listener = bind_listener(&self.listen_address).await?;
        let acceptor = if self.tls_cert.is_empty() {
            None
        } else {
            Some(tls::acceptor(&self.tls_cert, &self.tls_key)?)
        };
        let actual = listener
            .local_addr()
            .map_err(|error| format!("read HTTP listener address: {error}"))?;
        // The memory module is judged by the address the listener really
        // bound, before anything is announced or accepted.
        let app = match self.memory {
            Some(memory) => {
                memory_mount::check_bind(actual, acceptor.is_some())?;
                memory_mount::mount(self.app, memory, actual.port())
            }
            None => self.app,
        };
        let scheme = if acceptor.is_some() { "https" } else { "http" };
        eprintln!("LISTENING {scheme}://{actual}");
        serve(listener, app, shutdown_signal(), acceptor).await
    }
}

/// Starts the representative HTTP server and waits for SIGINT/SIGTERM.
///
/// The listener is bound before readiness is printed, so port `0` is safe for
/// the differential harness and the emitted address is the actual socket.
pub async fn run(config: HttpConfig) -> Result<(), String> {
    prepare(config)?.serve().await
}

/// Accepts connections until `shutdown` resolves, then drains active ones.
async fn serve(
    listener: tokio::net::TcpListener,
    app: Router,
    shutdown: impl std::future::Future<Output = ()>,
    acceptor: Option<tokio_rustls::TlsAcceptor>,
) -> Result<(), String> {
    let mut make_service = app.into_make_service_with_connect_info::<SocketAddr>();
    let mut connection_builder = ConnectionBuilder::new();
    connection_builder
        .timer(TokioTimer::new())
        .header_read_timeout(Some(HTTP_HEADER_READ_TIMEOUT))
        // Hyper's limit must stay above Go's header budget so that the
        // 431 decision is `go_http::connection_precheck`'s and deterministic.
        .max_buf_size(HTTP_MAX_HEADER_BYTES + 8192)
        .max_headers(HTTP_MAX_HEADER_FIELDS);
    let connection_builder = connection_builder;
    let (shutdown_tx, shutdown_rx) = tokio::sync::watch::channel(());
    tokio::pin!(shutdown);
    let mut active = tokio::task::JoinSet::new();

    loop {
        while active.try_join_next().is_some() {}
        let accepted = tokio::select! {
            result = listener.accept() => Some(result),
            _ = &mut shutdown => None,
        };
        let Some(accepted) = accepted else {
            drop(shutdown_tx);
            if !drain_active_connections(&mut active, HTTP_SHUTDOWN_TIMEOUT).await {
                return Err("HTTP server shutdown: deadline exceeded".to_owned());
            }
            break;
        };
        let (io, remote_addr) = match accepted {
            Ok(connection) => connection,
            Err(error) => {
                eprintln!("accept HTTP connection failed: {error}");
                tokio::time::sleep(Duration::from_secs(1)).await;
                continue;
            }
        };

        // Keep a duplicate of the socket so it outlives hyper's connection
        // (hyper drops the stream as soon as it gives up on an unread request
        // body). Closing a socket that still has unread inbound data makes the
        // kernel send RST, which can destroy the response the client has not
        // read yet.
        let (io, linger_socket) = match io.into_std() {
            Ok(std_stream) => {
                let linger_socket = std_stream.try_clone().ok();
                match tokio::net::TcpStream::from_std(std_stream) {
                    Ok(io) => (io, linger_socket),
                    Err(error) => {
                        eprintln!("register HTTP connection failed: {error}");
                        continue;
                    }
                }
            }
            Err(error) => {
                eprintln!("prepare HTTP connection failed: {error}");
                continue;
            }
        };
        // A second handle on the socket lets the front door write Go's
        // close-delimited connection errors byte for byte (hyper frames
        // every streamed HTTP/1.1 body as chunked).
        // Not over TLS: the plaintext socket handle must never carry bytes of a
        // TLS session (the connection error then uses hyper's framing).
        let raw_socket: Option<Arc<std::net::TcpStream>> = linger_socket
            .as_ref()
            .filter(|_| acceptor.is_none())
            .and_then(|socket| socket.try_clone().ok())
            .map(Arc::new);
        let raw_answered = Arc::new(AtomicBool::new(false));
        let request_raw_answered = Arc::clone(&raw_answered);
        let unread_body = ConnectionLinger::default();
        let request_linger = unread_body.clone();
        let tower_service = make_service
            .call(remote_addr)
            .await
            .unwrap_or_else(|error| match error {});
        // Track consumption outside the router, including auth middleware,
        // fallbacks and capped/timeout reads, not just individual handlers.
        let tower_service = tower::service_fn(move |request: Request<hyper::body::Incoming>| {
            let service = tower_service.clone();
            let linger = request_linger.clone();
            let raw_socket = raw_socket.clone();
            let raw_answered = Arc::clone(&request_raw_answered);
            async move {
                let complete = Arc::new(AtomicBool::new(false));
                let body_complete = Arc::clone(&complete);
                let request = request.map(|body| {
                    let body = Body::new(body);
                    body_complete.store(body.is_end_stream(), Ordering::SeqCst);
                    Body::new(TrackedRequestBody {
                        body,
                        complete: body_complete,
                    })
                });
                // Go's http.Server answers some requests before routing.
                let (parts, body) = request.into_parts();
                let rejected = go_http::connection_precheck(&parts);
                let request = Request::from_parts(parts, body);
                let mut response = match rejected {
                    Some(response) => response,
                    None => service
                        .oneshot(request)
                        .await
                        .unwrap_or_else(|error| match error {}),
                };
                if response
                    .extensions()
                    .get::<memory_mount::DropConnection>()
                    .is_some()
                {
                    // The memory module is over its bound: close without a
                    // byte (Brain drops the stream of a connection over its cap).
                    raw_answered.store(true, Ordering::SeqCst);
                    return Err(RawAnswered);
                }
                if let Some(wire) = go_http::close_delimited_wire(&response) {
                    // Go writes these itself and closes after a bounded
                    // linger; the hyper response is never sent.
                    if let Some(socket) = raw_socket.as_deref() {
                        raw_answered.store(true, Ordering::SeqCst);
                        linger.set();
                        write_raw(socket, &wire).await;
                        return Err(RawAnswered);
                    }
                }
                go_http::apply_go_reason_phrase(&mut response);
                if !complete.load(Ordering::SeqCst) {
                    linger.set();
                    // An unread body must never be interpreted as the next
                    // keep-alive request, even if a handler retains a drain task.
                    response
                        .headers_mut()
                        .insert(header::CONNECTION, HeaderValue::from_static("close"));
                }
                Ok::<_, RawAnswered>(response)
            }
        });
        let hyper_service = TowerToHyperService::new(tower_service);
        let builder = connection_builder.clone();
        let mut connection_shutdown = shutdown_rx.clone();
        let tls_acceptor = acceptor.clone();
        active.spawn(async move {
            // The same drive loop for a plaintext socket and a TLS session.
            macro_rules! drive {
                ($io:expr) => {{
                    let connection = builder.serve_connection(TokioIo::new($io), hyper_service);
                    let mut connection = std::pin::pin!(connection);
                    tokio::select! {
                        result = &mut connection => {
                            if let Err(error) = result
                                && !raw_answered.load(Ordering::SeqCst)
                            {
                                eprintln!("HTTP connection failed: {error}");
                            }
                        }
                        _ = connection_shutdown.changed() => {
                            connection.as_mut().graceful_shutdown();
                            let _ = connection.await;
                        }
                    }
                }};
            }
            match tls_acceptor {
                None => drive!(io),
                Some(tls_acceptor) => {
                    let mut io = io;
                    let Some(header) = tls::peek_record_header(&io).await else {
                        return;
                    };
                    if tls::looks_like_http(&header) {
                        let _ = tls::reply_plaintext_on_tls(&mut io).await;
                        return;
                    }
                    match tokio::time::timeout(tls::HANDSHAKE_TIMEOUT, tls_acceptor.accept(io))
                        .await
                    {
                        Ok(Ok(session)) => drive!(session),
                        Ok(Err(error)) => {
                            eprintln!("http: TLS handshake error from {remote_addr}: {error}");
                            // Go answers a failed handshake with a fatal alert
                            // record (rustls does not flush one for malformed
                            // records); the alert bytes differ between stacks.
                            let text = error.to_string();
                            if !text.contains("received fatal alert")
                                && let Some(socket) = linger_socket.as_ref()
                            {
                                let description: u8 = if text.contains("corrupt message") {
                                    50 // decode_error
                                } else if text.contains("protocol version") {
                                    70 // protocol_version
                                } else {
                                    40 // handshake_failure
                                };
                                write_raw(
                                    socket,
                                    &[0x15, 0x03, 0x03, 0x00, 0x02, 0x02, description],
                                )
                                .await;
                            }
                            // Unread handshake bytes would turn the close into a
                            // reset and destroy the alert the client is owed.
                            unread_body.set();
                        }
                        Err(_) => {
                            eprintln!("http: TLS handshake error from {remote_addr}: timeout");
                        }
                    }
                }
            }
            if unread_body.is_set()
                && let Some(socket) = linger_socket
            {
                linger_close(socket).await;
            }
        });
    }
    Ok(())
}

/// Ends a connection whose reply the front door wrote on the socket itself.
#[derive(Debug)]
struct RawAnswered;

impl std::fmt::Display for RawAnswered {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("connection answered at the front door")
    }
}

impl std::error::Error for RawAnswered {}

/// Writes `bytes` to a non-blocking socket, waiting out a full send buffer.
async fn write_raw(mut socket: &std::net::TcpStream, bytes: &[u8]) {
    use std::io::Write as _;
    let mut written = 0;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while written < bytes.len() && tokio::time::Instant::now() < deadline {
        match socket.write(&bytes[written..]) {
            Ok(0) | Err(_) => break,
            Ok(count) => written += count,
        }
        if written < bytes.len() {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    }
}

/// Observes actual body consumption without buffering or changing body limits.
/// In particular, reaching a declared Content-Length need not require an extra
/// poll returning None; hyper can signal end-of-stream on the final data frame.
struct TrackedRequestBody {
    body: Body,
    complete: Arc<AtomicBool>,
}

impl hyper::body::Body for TrackedRequestBody {
    type Data = Bytes;
    type Error = axum::Error;

    fn poll_frame(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
    ) -> Poll<Option<Result<hyper::body::Frame<Bytes>, Self::Error>>> {
        let result = Pin::new(&mut self.body).poll_frame(cx);
        if matches!(result, Poll::Ready(None)) || self.body.is_end_stream() {
            self.complete.store(true, Ordering::SeqCst);
        }
        result
    }

    fn is_end_stream(&self) -> bool {
        self.body.is_end_stream()
    }

    fn size_hint(&self) -> hyper::body::SizeHint {
        self.body.size_hint()
    }
}

/// Marks a connection whose handler answered without consuming the whole
/// request body. Set at the common response boundary in [`serve`].
#[derive(Clone, Default)]
struct ConnectionLinger(Arc<AtomicBool>);

impl ConnectionLinger {
    fn set(&self) {
        self.0.store(true, Ordering::SeqCst);
    }

    fn is_set(&self) -> bool {
        self.0.load(Ordering::SeqCst)
    }
}

/// Mirrors Go's `closeWriteAndWait`: shut down the write half, then keep
/// discarding inbound data for a bounded time before the socket is closed, so
/// a client still uploading an over-limit body receives the response instead
/// of a TCP reset.
async fn linger_close(socket: std::net::TcpStream) {
    let Ok(mut socket) = tokio::net::TcpStream::from_std(socket) else {
        return;
    };
    let _ = socket.shutdown().await;
    let mut sink = [0_u8; 16 << 10];
    let _ = tokio::time::timeout(CONNECTION_LINGER, async {
        let mut total = 0;
        while total < CONNECTION_LINGER_MAX_BYTES {
            match socket.read(&mut sink).await {
                Ok(0) | Err(_) => break,
                Ok(read) => total += read,
            }
        }
    })
    .await;
}

async fn drain_active_connections(
    active: &mut tokio::task::JoinSet<()>,
    timeout: Duration,
) -> bool {
    if tokio::time::timeout(timeout, async {
        while active.join_next().await.is_some() {}
    })
    .await
    .is_ok()
    {
        return true;
    }

    active.abort_all();
    while active.join_next().await.is_some() {}
    false
}

fn refresh_server_index(vault_root: &Path) -> Result<(), String> {
    let directory = vault_root.join(".symdesk/server");
    let path = directory.join("sidecar.db");
    let mut sidecar = symdesk_index::Sidecar::open(&path)
        .map_err(|error| format!("open server sidecar: {error}"))?;
    sidecar
        .refresh_index(vault_root)
        .map_err(|error| format!("index vault: {error}"))
}

/// A write through the API changes the vault, so the next snapshot must not
/// wait for the file watcher to say so (Go's watcher event arrives before the
/// next request; FSEvents can lag behind it).
async fn invalidate_snapshot_after_write(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
    next: Next,
) -> Response {
    let reads = matches!(
        *request.method(),
        Method::GET | Method::HEAD | Method::OPTIONS
    );
    let response = next.run(request).await;
    if !reads {
        state.snapshot_cache.mark_dirty();
    }
    response
}

fn router(state: Arc<AppState>) -> Router {
    let protected = Router::new()
        .route("/api/v1/status", get(handle_status))
        .route("/api/v1/snapshot", get(handle_snapshot))
        .route("/api/v1/files", get(handle_file).put(handle_put_file))
        .route("/api/v1/jobs", get(handle_jobs))
        .route("/api/v1/jobs/retry", axum::routing::post(handle_retry_job))
        .route("/api/v1/command", post(handle_command_validation))
        .route("/api/v1/ai/ask", post(handle_ai_ask))
        .route("/api/v1/ai/transform", post(handle_ai_transform))
        .route("/api/v1/worker/input", get(handle_worker_input))
        .route(
            "/api/v1/worker/fail",
            axum::routing::post(handle_worker_fail),
        )
        .route(
            "/api/v1/worker/lease",
            axum::routing::post(handle_worker_lease),
        )
        .route(
            "/api/v1/worker/complete",
            axum::routing::post(handle_worker_complete),
        )
        .route(
            "/api/v1/ingest",
            post(handle_ingest).layer(DefaultBodyLimit::max(MAX_MULTIPART_REQUEST_BYTES)),
        )
        .route("/api/v1/notebooks", get(handle_notebooks))
        .route("/api/v1/notebooks/{id}", get(handle_notebook))
        .route("/api/v1/shares", get(handle_shares))
        .route("/api/v1/share", post(handle_create_share))
        .route(
            "/api/v1/share/{id}",
            axum::routing::delete(handle_revoke_share),
        )
        .layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            authenticate,
        ))
        .layer(middleware::from_fn_with_state(
            Arc::clone(&state),
            invalidate_snapshot_after_write,
        ));
    let routes = Router::new()
        .route("/healthz", get(handle_health))
        .route("/s/{token}", get(handle_access_share))
        .merge(protected)
        .fallback(handle_not_found)
        .with_state(state);
    // `Router::layer` only wraps routes that matched, so Go's ServeMux
    // decisions (path cleaning, 404/405 before authentication) must run in
    // front of the whole router.
    let app = tower::ServiceBuilder::new()
        .layer(middleware::from_fn(security_headers))
        .layer(middleware::from_fn(go_http::serve_mux))
        .layer(middleware::from_fn(request_timeout))
        .layer(middleware::from_fn(normalize_method_not_allowed))
        .service(routes);
    Router::new().fallback_service(app)
}

async fn authenticate(
    State(state): State<Arc<AppState>>,
    mut request: Request<Body>,
    next: Next,
) -> Response {
    let provided = request
        .headers()
        .get(header::AUTHORIZATION)
        .and_then(|value| value.to_str().ok())
        .map(|value| value.trim().strip_prefix("Bearer ").unwrap_or(value).trim())
        .unwrap_or_default();
    let role = authenticate_named_user(&state, provided).or_else(|| {
        if constant_time_equal(provided.as_bytes(), &state.token) {
            Some(AuthRole::Admin)
        } else if state
            .worker_token
            .as_deref()
            .is_some_and(|token| constant_time_equal(provided.as_bytes(), token))
        {
            Some(AuthRole::Worker)
        } else {
            None
        }
    });
    let Some(role) = role else {
        let ip = client_ip(&request);
        let retry_after = state
            .auth_failures
            .lock()
            .ok()
            .and_then(|mut throttle| throttle.record(&ip));
        let status = if let Some(retry_after) = retry_after {
            let mut response = json_error(
                StatusCode::TOO_MANY_REQUESTS,
                "too many authentication attempts",
            );
            response.headers_mut().insert(
                header::RETRY_AFTER,
                HeaderValue::from_str(&retry_after_seconds(retry_after).to_string())
                    .unwrap_or_else(|_| HeaderValue::from_static("1")),
            );
            response
        } else {
            json_error(StatusCode::UNAUTHORIZED, "authentication required")
        };
        let mut response = status;
        response
            .headers_mut()
            .insert(header::WWW_AUTHENTICATE, HeaderValue::from_static("Bearer"));
        return response;
    };
    if !role.is_admin() && route_requires_admin(request.method(), request.uri().path()) {
        return json_error(StatusCode::FORBIDDEN, "admin role required");
    }
    if role.is_named_user()
        && !role.is_admin()
        && !named_user_route_allowed(request.method(), request.uri().path())
    {
        return json_error(StatusCode::FORBIDDEN, "admin role required");
    }
    request.extensions_mut().insert(role);
    next.run(request).await
}

fn authenticate_named_user(state: &AppState, provided: &str) -> Option<AuthRole> {
    if provided.is_empty() {
        return None;
    }
    let root = open_current_root(state).ok()?;
    let users = read_acl_file::<StoredUser>(&root, ".symdesk/users.json").ok()?;
    let target = symdesk_vault::sha256_hex(provided.as_bytes());
    let mut matched = None;
    for user in users {
        let equal = constant_time_equal(user.token_hash.as_bytes(), target.as_bytes());
        if equal && matched.is_none() {
            matched = Some(AuthRole::User {
                name: user.name,
                roles: user.roles,
            });
        }
    }
    matched
}

fn named_user_route_allowed(method: &Method, path: &str) -> bool {
    let read_method = method == Method::GET || method == Method::HEAD;
    if path == "/api/v1/status" && (method == Method::GET || method == Method::HEAD) {
        return true;
    }
    if path == "/api/v1/files"
        && (method == Method::GET || method == Method::HEAD || method == Method::PUT)
    {
        return true;
    }
    if path == "/api/v1/ai/transform" && method == Method::POST {
        return true;
    }
    if path == "/api/v1/ai/ask" && method == Method::POST {
        return true;
    }
    if read_method
        && (path == "/api/v1/snapshot"
            || path == "/api/v1/notebooks"
            || path
                .strip_prefix("/api/v1/notebooks/")
                .is_some_and(|id| !id.is_empty() && !id.contains('/')))
    {
        return true;
    }
    if (path == "/api/v1/shares" && read_method)
        || (path == "/api/v1/share" && method == Method::POST)
        || (method == Method::DELETE
            && path
                .strip_prefix("/api/v1/share/")
                .is_some_and(|id| !id.is_empty() && !id.contains('/')))
    {
        return true;
    }
    // Go's worker handlers check no role: any authenticated principal, including
    // a named user without the `worker` role, may lease, read, complete and fail.
    (path == "/api/v1/worker/lease" && method == Method::POST)
        || (path == "/api/v1/worker/input" && method == Method::GET)
        || (path == "/api/v1/worker/complete" && method == Method::POST)
        || (path == "/api/v1/worker/fail" && method == Method::POST)
}

fn route_requires_admin(method: &Method, path: &str) -> bool {
    (path == "/api/v1/jobs" && (method == Method::GET || method == Method::HEAD))
        || (path == "/api/v1/jobs/retry" && method == Method::POST)
        || (path == "/api/v1/ingest" && method == Method::POST)
        || (path == "/api/v1/command" && method == Method::POST)
}

#[derive(Debug)]
struct RemoteCommandRequest {
    arguments: Option<Vec<String>>,
    stdin: Option<String>,
}

/// Why a `/api/v1/command` body was rejected; `Go` carries the exact
/// `encoding/json` wording the Go server reports after `invalid JSON: `.
enum CommandParseError {
    Incomplete,
    Go(String),
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct AiTransformRequest {
    #[serde(default, deserialize_with = "deserialize_null_string")]
    text: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    intent: String,
}

#[derive(Serialize)]
struct AiTransformAnswer<'a> {
    #[serde(rename = "type")]
    event_type: &'static str,
    text: &'a str,
}

#[derive(Deserialize)]
struct OllamaGenerateChunk {
    #[serde(default, deserialize_with = "deserialize_null_string")]
    response: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct AiAskRequest {
    #[serde(default, deserialize_with = "deserialize_null_string")]
    query: String,
    #[serde(default, deserialize_with = "deserialize_null_string")]
    notebook: String,
}

#[derive(Serialize)]
struct AiCitationWarning {
    path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    line: Option<usize>,
}

#[derive(Debug)]
enum AiBodyReadError {
    Invalid(String),
    Timeout,
}

#[derive(Serialize)]
struct AiAskEvent<'a> {
    #[serde(rename = "type")]
    event_type: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    text: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    title: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    snippet: Option<&'a str>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "serialize_go_f64"
    )]
    score: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tool_name: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    citation_warnings: Option<&'a [AiCitationWarning]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    read_paths: Option<&'a [String]>,
}

fn serialize_go_f64<S>(value: &Option<f64>, serializer: S) -> Result<S::Ok, S::Error>
where
    S: serde::Serializer,
{
    let Some(value) = value else {
        return serializer.serialize_none();
    };
    if value.is_finite()
        && value.fract() == 0.0
        && (*value >= i64::MIN as f64)
        && (*value < i64::MAX as f64)
    {
        serializer.serialize_i64(*value as i64)
    } else {
        serializer.serialize_f64(*value)
    }
}

#[cfg(test)]
mod ai_ask_score_tests {
    use serde::Serialize;

    #[derive(Serialize)]
    struct ScoreEvent {
        #[serde(
            skip_serializing_if = "Option::is_none",
            serialize_with = "super::serialize_go_f64"
        )]
        score: Option<f64>,
    }

    #[test]
    fn hybrid_event_score_keeps_go_float64_json_format() {
        assert_eq!(
            serde_json::to_string(&ScoreEvent { score: Some(1.0) }).unwrap(),
            r#"{"score":1}"#
        );
        assert_eq!(
            serde_json::to_string(&ScoreEvent { score: Some(0.5) }).unwrap(),
            r#"{"score":0.5}"#
        );
        assert_eq!(
            serde_json::to_string(&ScoreEvent {
                score: Some(f64::from(0.1_f32)),
            })
            .unwrap(),
            r#"{"score":0.10000000149011612}"#
        );
        assert_eq!(
            serde_json::to_string(&ScoreEvent { score: None }).unwrap(),
            "{}"
        );
    }
}

/// SEC-002: values that must never reach a client through an upstream error
/// text: the provider API key (configuration and environment) and the server
/// bearer tokens. Go forwards the upstream body verbatim, so a provider that
/// echoes its credential would hand it to the caller; Rust redacts it.
fn ai_secret_values(state: &AppState, config: &symdesk_core::config::Config) -> Vec<String> {
    let mut values = vec![
        config.api_key_reference().to_owned(),
        String::from_utf8_lossy(&state.token).into_owned(),
    ];
    if let Some(worker) = &state.worker_token {
        values.push(String::from_utf8_lossy(worker).into_owned());
    }
    if let Ok(Some(key)) = symdesk_core::config::environment_value("SYMDESK_LLM_API_KEY") {
        values.push(key);
    }
    values.retain(|value| value.len() >= 8);
    values
}

fn redact_ai_secrets(secrets: &[String], text: &str) -> String {
    secrets.iter().fold(text.to_owned(), |text, secret| {
        text.replace(secret, "[redacted]")
    })
}

async fn handle_ai_transform(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
) -> Response {
    if let Some(response) = ai_rate_limit_response(&state, &request) {
        return response;
    }
    let body = match read_ai_request_body(
        request.into_body(),
        MAX_AI_TRANSFORM_BODY_BYTES.saturating_add(1),
    )
    .await
    {
        Ok(body) => body,
        Err(AiBodyReadError::Invalid(error)) => {
            return json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {error}"));
        }
        Err(AiBodyReadError::Timeout) => {
            return json_error(StatusCode::REQUEST_TIMEOUT, "request timed out");
        }
    };
    let decoded = match go_json::decode(&go_json::AI_TRANSFORM, &body) {
        Ok(decoded) => decoded,
        Err(failure) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                &format!("invalid JSON: {}", failure.text()),
            );
        }
    };
    let mut input = AiTransformRequest {
        text: decoded.text("text"),
        intent: decoded.text("intent"),
    };
    input.text = input.text.trim().to_owned();
    input.intent = input.intent.trim().to_owned();
    if input.text.is_empty() {
        return json_error(StatusCode::BAD_REQUEST, "text is required");
    }
    if input.intent.is_empty() {
        input.intent = "summarize".to_owned();
    }

    // Go's service constructor falls back to DefaultConfig when config.Load
    // fails. Resolve once here, then render the fallback directly so a child
    // process cannot reload a changed provider config after this safety check.
    let config = match ai_transform_config_or_default(load_ai_transform_config()) {
        Ok(config) => config,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let fallback = ai_transform_fallback_text(&config);
    let configured_ollama = if fallback.is_none() {
        match (&*config.llm_provider, config.ollama_url.as_str()) {
            // Go's streamLLM has dedicated Hermes and Anthropic branches; all
            // other valid providers (including "openai") fall back to Ollama.
            ("" | "ollama" | "openai", url) if !url.is_empty() => {
                match local_ollama_endpoint(url) {
                    Some(endpoint) => Some(endpoint),
                    None => {
                        return json_error(
                            StatusCode::NOT_IMPLEMENTED,
                            "configured AI provider endpoint is outside the supported loopback HTTP subset",
                        );
                    }
                }
            }
            _ => {
                return json_error(
                    StatusCode::NOT_IMPLEMENTED,
                    "configured AI provider streaming is not implemented",
                );
            }
        }
    } else {
        None
    };

    let (sender, receiver) = mpsc::channel(2);
    if let Some(text) = fallback {
        if !send_ai_transform_answer(&sender, text).await
            || sender
                .send(Ok(Bytes::from_static(b"{\"type\":\"done\"}\n")))
                .await
                .is_err()
        {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "failed to build transform stream",
            );
        }
    } else if let Some(endpoint) = configured_ollama {
        let prompt = build_ai_transform_prompt(&config.language, &input.text, &input.intent);
        let model = match symdesk_core::config::environment_value("SYMDESK_OLLAMA_MODEL") {
            Ok(value) => value,
            Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
        }
        .filter(|model| !model.is_empty())
        .unwrap_or_else(|| "llama3.2".to_owned());
        let provider_sender = sender.clone();
        let secrets = ai_secret_values(&state, &config);
        tokio::spawn(async move {
            let mut answer_capture = None;
            match stream_ollama(
                &endpoint,
                &model,
                &prompt,
                &provider_sender,
                AI_PROVIDER_TIMEOUT,
                &mut answer_capture,
                false,
            )
            .await
            {
                Ok(true) => {}
                Ok(false) => return,
                Err(error) => {
                    let message = format!(
                        "⚠️ Request failed: {}\n",
                        redact_ai_secrets(&secrets, &error.to_string())
                    );
                    if !send_ai_transform_answer(&provider_sender, &message).await {
                        return;
                    }
                }
            }
            let _ = provider_sender
                .send(Ok(Bytes::from_static(b"{\"type\":\"done\"}\n")))
                .await;
        });
    }
    drop(sender);
    let mut response = Response::new(Body::from_stream(CommandBodyStream(receiver)));
    *response.status_mut() = StatusCode::OK;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/x-ndjson"),
    );
    response
}

fn local_ollama_endpoint(base_url: &str) -> Option<hyper::Uri> {
    local_ollama_endpoint_for_path(base_url, "/api/generate")
}

pub(crate) fn local_ollama_endpoint_for_path(
    base_url: &str,
    endpoint_path: &str,
) -> Option<hyper::Uri> {
    let parsed = base_url.parse::<hyper::Uri>().ok()?;
    if parsed.scheme_str()? != "http" {
        return None;
    }
    let authority = parsed.authority()?;
    if authority.as_str().contains('@') {
        return None;
    }
    let host = parsed.host()?;
    let loopback = host
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse::<IpAddr>()
        .is_ok_and(|address| address.is_loopback());
    if !loopback {
        return None;
    }
    format!("http://{authority}{endpoint_path}").parse().ok()
}

fn build_ai_ask_prompt(
    language: &str,
    query: &str,
    documents: &[(String, String, String, String, f64)],
) -> String {
    let mut prompt = String::from(
        "You are the assistant of a local Markdown vault. Answer the question exclusively based on the following note excerpts. If the excerpts do not contain the answer, say so honestly. Refer to notes as [[path]].",
    );
    if language.is_empty() {
        prompt.push_str(" Answer in the language of the query.\n\n");
    } else {
        prompt.push_str(" Answer in ");
        prompt.push_str(language);
        prompt.push_str(".\n\n");
    }
    for (_, path, title, snippet, _) in documents.iter().take(5) {
        let snippet = if snippet.len() > 1500 {
            String::from_utf8_lossy(&snippet.as_bytes()[..1500]).into_owned()
        } else {
            snippet.clone()
        };
        prompt.push_str(&format!("--- Note [[{path}]] ({title}) ---\n{snippet}\n\n"));
    }
    prompt.push_str("Question: ");
    prompt.push_str(query);
    prompt.push('\n');
    prompt
}

fn build_ai_transform_prompt(language: &str, text: &str, intent: &str) -> String {
    let instruction = match intent {
        "summarize" => {
            "Summarize the following text concisely. Return only the summary, without introductory remarks."
        }
        "continue" => {
            "Continue the following text in a meaningful way, keeping the same style and tone. Return only the continuation, not the original text."
        }
        _ => {
            "Rewrite the following text more clearly and fluently, without changing its meaning. Return only the revised text."
        }
    };
    let language_instruction = if language.is_empty() {
        " Answer in the language of the input text as pure Markdown text.\n\n---\n"
    } else {
        return format!(
            "{instruction} Answer in {language} as pure Markdown text.\n\n---\n{text}\n---\n"
        );
    };
    format!("{instruction}{language_instruction}{text}\n---\n")
}

async fn send_ai_transform_answer(
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    text: &str,
) -> bool {
    let Ok(encoded) = serde_json::to_string(&AiTransformAnswer {
        event_type: "answer",
        text,
    }) else {
        return false;
    };
    let encoded = encoded
        .replace('&', "\\u0026")
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    let mut bytes = encoded.into_bytes();
    bytes.push(b'\n');
    sender.send(Ok(Bytes::from(bytes))).await.is_ok()
}

async fn send_ai_ask_answer(sender: &mpsc::Sender<Result<Bytes, io::Error>>, text: &str) -> bool {
    let mut events = Vec::with_capacity(1);
    if push_ai_ask_event(
        &mut events,
        AiAskEvent {
            event_type: "answer",
            text: Some(text),
            path: None,
            title: None,
            snippet: None,
            score: None,
            tool_name: None,
            status: None,
            citation_warnings: None,
            read_paths: None,
        },
    )
    .is_err()
    {
        return false;
    }
    let Some(event) = events.pop() else {
        return false;
    };
    sender.send(Ok(event)).await.is_ok()
}

async fn stream_ollama(
    endpoint: &hyper::Uri,
    model: &str,
    prompt: &str,
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    timeout: Duration,
    answer_capture: &mut Option<String>,
    ask_events: bool,
) -> Result<bool, String> {
    let body = serde_json::to_vec(&json!({"model": model, "prompt": prompt, "stream": true}))
        .map_err(|error| format!("ollama: llmkit: provider_error: encode request: {error}"))?;
    let request = Request::builder()
        .method(Method::POST)
        .uri(endpoint.clone())
        .header(header::ACCEPT, "application/json")
        .header(header::CONTENT_TYPE, "application/json")
        .body(Body::from(body))
        .map_err(|error| format!("ollama: llmkit: provider_error: build request: {error}"))?;
    let mut connector = HttpConnector::new();
    connector.enforce_http(true);
    let client: HttpClient<HttpConnector, Body> =
        HttpClient::builder(TokioExecutor::new()).build(connector);
    let deadline = tokio::time::Instant::now() + timeout;
    let response = tokio::select! {
        _ = sender.closed() => return Ok(false),
        result = tokio::time::timeout_at(deadline, client.request(request)) => match result {
            Ok(Ok(response)) => response,
            Ok(Err(error)) => return Err(format!("ollama: llmkit: transport_error: {error}")),
            Err(_) => return Err("ollama: llmkit: transport_error: context deadline exceeded".to_owned()),
        },
    };
    if response.status().as_u16() >= 300 {
        let status = response.status().as_u16();
        let body = match read_provider_error_body(response.into_body(), sender, deadline).await? {
            Some(body) => body,
            None => return Ok(false),
        };
        return Err(format_provider_status_error(status, &body));
    }

    let mut stream = response.into_body();
    let mut pending = Vec::with_capacity(64 * 1024);
    let mut started = false;
    loop {
        let frame = tokio::select! {
            _ = sender.closed() => return Ok(false),
            result = tokio::time::timeout_at(deadline, stream.frame()) => match result {
                Ok(Some(Ok(frame))) => frame,
                Ok(None) => break,
                Ok(Some(Err(error))) if started => return Err(format!("ollama: llmkit: transport_error: stream interrupted: {error}")),
                Ok(Some(Err(error))) => return Err(format!("ollama: llmkit: transport_error: {error}")),
                Err(_) if started => return Err("ollama: llmkit: transport_error: stream interrupted: context deadline exceeded".to_owned()),
                Err(_) => return Err("ollama: llmkit: transport_error: context deadline exceeded".to_owned()),
            },
        };
        let Ok(data) = frame.into_data() else {
            continue;
        };
        let mut remaining = data.as_ref();
        while let Some(newline) = remaining.iter().position(|byte| *byte == b'\n') {
            if pending.len().saturating_add(newline) > AI_PROVIDER_MAX_LINE_BYTES {
                return Err(ollama_line_too_long());
            }
            pending.extend_from_slice(&remaining[..newline]);
            if !pending.is_empty() {
                started = true;
                if !send_ollama_generate_line(sender, &pending, answer_capture, ask_events).await? {
                    return Ok(false);
                }
                pending.clear();
            }
            remaining = &remaining[newline + 1..];
        }
        if pending.len().saturating_add(remaining.len()) > AI_PROVIDER_MAX_LINE_BYTES {
            return Err(ollama_line_too_long());
        }
        pending.extend_from_slice(remaining);
    }
    if !pending.is_empty()
        && !send_ollama_generate_line(sender, &pending, answer_capture, ask_events).await?
    {
        return Ok(false);
    }
    Ok(true)
}

fn ollama_line_too_long() -> String {
    "ollama: llmkit: transport_error: bufio.Scanner: token too long".to_owned()
}

async fn send_ollama_generate_line(
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    line: &[u8],
    answer_capture: &mut Option<String>,
    ask_events: bool,
) -> Result<bool, String> {
    let line = line.strip_suffix(b"\r").unwrap_or(line);
    if line.is_empty() {
        return Ok(true);
    }
    let chunk: OllamaGenerateChunk = serde_json::from_slice(line).map_err(|error| {
        format!("ollama: llmkit: provider_error: decode generate chunk: {error}")
    })?;
    if chunk.response.is_empty() {
        Ok(true)
    } else if ask_events {
        if let Some(answer) = answer_capture {
            answer.push_str(&chunk.response);
        }
        Ok(send_ai_ask_answer(sender, &chunk.response).await)
    } else {
        Ok(send_ai_transform_answer(sender, &chunk.response).await)
    }
}

async fn read_provider_error_body(
    mut body: hyper::body::Incoming,
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    deadline: tokio::time::Instant,
) -> Result<Option<Vec<u8>>, String> {
    let mut bytes = Vec::with_capacity(8 << 10);
    while bytes.len() < 8 << 10 {
        let frame = tokio::select! {
            _ = sender.closed() => return Ok(None),
            result = tokio::time::timeout_at(deadline, body.frame()) => match result {
                Ok(Some(Ok(frame))) => frame,
                Ok(None) => break,
                Ok(Some(Err(error))) => return Err(format!("ollama: llmkit: transport_error: {error}")),
                Err(_) => return Err("ollama: llmkit: transport_error: context deadline exceeded".to_owned()),
            },
        };
        if let Ok(data) = frame.into_data() {
            let remaining = (8 << 10) - bytes.len();
            bytes.extend_from_slice(&data[..data.len().min(remaining)]);
        }
    }
    Ok(Some(bytes))
}

fn format_provider_status_error(status: u16, body: &[u8]) -> String {
    let body = String::from_utf8_lossy(body);
    let body = body.trim();
    let body = if body.len() > 512 {
        String::from_utf8_lossy(&body.as_bytes()[..512]).into_owned()
    } else {
        body.to_owned()
    };
    let code = match status {
        401 | 403 => "auth_failure",
        429 => "rate_limited",
        404 => "model_not_found",
        400 if [
            "context_length_exceeded",
            "maximum context length",
            "context window",
            "too many tokens",
            "input length exceeds",
        ]
        .iter()
        .any(|marker| body.to_ascii_lowercase().contains(marker)) =>
        {
            "context_overflow"
        }
        _ => "provider_error",
    };
    let detail = if body.is_empty() {
        String::new()
    } else {
        format!(": {body}")
    };
    format!("ollama: llmkit: {code} (status {status}){detail}")
}

/// One source returned by Go-compatible notebook-scoped Ask retrieval.
#[derive(Clone, Debug, PartialEq)]
pub struct NotebookAskSearchHit {
    /// Vault-relative path with forward slashes for logical scope matching.
    pub path: String,
    /// Native `filepath.Rel` spelling used by citations and prompt links.
    pub native_path: String,
    pub title: String,
    pub snippet: String,
    pub score: f64,
}

/// Searches only the sources named by a notebook and adds Go's unmatched
/// source excerpt fallback. This is shared by the HTTP Ask handler and the
/// offline MCP Ask path so neither can widen retrieval beyond the notebook.
pub fn search_notebook_ask_sources(
    vault_root: &Path,
    notebook_ref: &str,
    query: &str,
    sidecar: &Sidecar,
) -> Result<(Vec<NotebookAskSearchHit>, Vec<String>), String> {
    let mut notebook_path = notebook_ref.trim().to_owned();
    if notebook_path.is_empty() {
        return Err("notebook reference is required".to_owned());
    }
    if !notebook_path.ends_with(".md") {
        notebook_path.push_str(".md");
    }
    if !notebook_path.starts_with("notebooks/") {
        let Some(name) = Path::new(&notebook_path).file_name() else {
            return Err("notebook not found".to_owned());
        };
        notebook_path = format!("notebooks/{}", name.to_string_lossy());
    }
    if secure_path(vault_root, &notebook_path).is_err() {
        return Err("notebook not found".to_owned());
    }
    let root_dir = cap_std::fs::Dir::open_ambient_dir(vault_root, cap_std::ambient_authority())
        .map_err(|error| format!("open vault root: {error}"))?;
    let notebook_bytes = read_root_file(&root_dir, Path::new(&notebook_path))
        .map_err(|_| "notebook not found".to_owned())?;
    let notebook =
        parse_notebook(&notebook_path, &notebook_bytes).map_err(|error| error.to_string())?;

    let mut sources = Vec::with_capacity(notebook.sources.len());
    let mut absolute_paths = Vec::with_capacity(notebook.sources.len());
    for source_path in notebook.sources {
        let Ok(absolute) = secure_path(vault_root, &source_path) else {
            continue;
        };
        let Ok(contents) = read_root_file(&root_dir, Path::new(&source_path)) else {
            continue;
        };
        let Ok(document) = parse_bytes(&source_path, &contents) else {
            continue;
        };
        let Some(absolute_path) = absolute.to_str().map(str::to_owned) else {
            continue;
        };
        absolute_paths.push(absolute_path);
        let Some((path, native_path)) = vault_relative_paths(Path::new(&source_path)) else {
            continue;
        };
        sources.push((path, native_path, document.title, document.body));
    }

    let in_scope = sources
        .iter()
        .map(|(path, _, _, _)| path.clone())
        .collect::<Vec<_>>();
    let search_hits = if query.trim().is_empty() {
        Vec::new()
    } else {
        sidecar
            .search_scoped(query, &absolute_paths)
            .map_err(|error| error.to_string())?
    };
    let mut matched = std::collections::HashSet::with_capacity(search_hits.len());
    let mut results = Vec::new();
    for hit in search_hits {
        let Some(relative) = path_relative_to_root(vault_root, &hit.path) else {
            continue;
        };
        let Some((path, native_path)) = vault_relative_paths(&relative) else {
            continue;
        };
        if sources.iter().any(|(source, _, _, _)| *source == path) {
            matched.insert(native_path.clone());
            results.push(NotebookAskSearchHit {
                path,
                native_path,
                title: hit.title,
                snippet: hit.snippet,
                score: 1.0,
            });
        }
    }
    for (path, native_path, title, body) in sources {
        if notebook_source_was_matched(&path, &matched) {
            continue;
        }
        let snippet = if body.len() > 1500 {
            String::from_utf8_lossy(&body.as_bytes()[..1500]).into_owned()
        } else {
            body
        };
        results.push(NotebookAskSearchHit {
            path,
            native_path,
            title,
            snippet,
            score: 0.0,
        });
    }
    Ok((results, in_scope))
}

async fn handle_ai_ask(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    request: Request<Body>,
) -> Response {
    // Go counts an AI request before decoding its body.
    if let Some(response) = ai_rate_limit_response(&state, &request) {
        return response;
    }
    let body =
        match read_ai_request_body(request.into_body(), MAX_AI_ASK_BODY_BYTES.saturating_add(1))
            .await
        {
            Ok(body) => body,
            Err(AiBodyReadError::Invalid(error)) => {
                return json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {error}"));
            }
            Err(AiBodyReadError::Timeout) => {
                return json_error(StatusCode::REQUEST_TIMEOUT, "request timed out");
            }
        };
    let decoded = match go_json::decode(&go_json::AI_ASK, &body) {
        Ok(decoded) => decoded,
        Err(failure) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                &format!("invalid JSON: {}", failure.text()),
            );
        }
    };
    let mut input = AiAskRequest {
        query: decoded.text("query"),
        notebook: decoded.text("notebook"),
    };
    input.query = input.query.trim().to_owned();
    input.notebook = input.notebook.trim().to_owned();
    let notebook_scoped = !input.notebook.is_empty();
    if input.query.is_empty() {
        return json_error(StatusCode::BAD_REQUEST, "query is required");
    }

    // Provider-backed Ask stays on the supported local Ollama and sidecar
    // response path. Unscoped retrieval can use the shared hybrid selector;
    // notebook scope remains sidecar-only. ACL filtering still precedes
    // context and citations.
    let config = match ai_transform_config_or_default(load_ai_transform_config()) {
        Ok(config) => config,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let configured_ollama = if ai_ask_provider_is_unconfigured(&config) {
        None
    } else {
        match (config.llm_provider.as_str(), config.ollama_url.as_str()) {
            ("" | "ollama" | "openai", url) => match local_ollama_endpoint(url) {
                Some(endpoint) => Some(endpoint),
                None => {
                    return json_error(
                        StatusCode::NOT_IMPLEMENTED,
                        "configured AI provider endpoint is outside the supported loopback HTTP subset",
                    );
                }
            },
            _ => {
                return json_error(
                    StatusCode::NOT_IMPLEMENTED,
                    "configured AI provider ask streaming is not implemented",
                );
            }
        }
    };
    let sidecar = match Sidecar::open(&state.vault_root.join(".symdesk/server/sidecar.db")) {
        Ok(sidecar) => sidecar,
        Err(error) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                &format!("retrieval unavailable: {error}"),
            );
        }
    };
    // Keep the normalized logical path for ACL/notebook comparisons, plus the
    // native filepath.Rel spelling for Go-compatible citations and prompts.
    let mut documents: Vec<(String, String, String, String, f64)> = Vec::new();
    let mut scoped_paths: Option<Vec<String>> = None;
    if input.notebook.is_empty() {
        let sources = SourceRegistry::open(&state.vault_root)
            .and_then(|registry| registry.list())
            .unwrap_or_default();
        let hybrid_results = {
            let vault_root = state.vault_root.clone();
            let query = input.query.clone();
            let sources = sources.clone();
            tokio::task::spawn_blocking(move || {
                hybrid_search_results_if_populated(&vault_root, &query, &sources, 5)
            })
            .await
            .ok()
            .and_then(Result::ok)
            .flatten()
        };
        let mut used_hybrid_results = false;
        if let Some(results) = hybrid_results {
            for result in results {
                let Some(document) = hybrid_ask_document(
                    &state.vault_root,
                    &sources,
                    &input.query,
                    result,
                    &sidecar,
                ) else {
                    continue;
                };
                documents.push(document);
            }
            used_hybrid_results = !documents.is_empty();
        }
        if documents.is_empty() {
            let hits_result = match symdesk_core::query::parse(&input.query) {
                Ok(plan) if plan.requires_sidecar() => sidecar
                    .search_plan(&state.vault_root, &input.query)
                    .map(|response| response.results),
                Err(_) => sidecar
                    .search_plan(&state.vault_root, &input.query)
                    .map(|response| response.results),
                _ => sidecar.search(&input.query),
            };
            let hits = match hits_result {
                Ok(hits) => hits,
                Err(error) => {
                    return json_error(
                        StatusCode::INTERNAL_SERVER_ERROR,
                        &format!("retrieval failed: {error}"),
                    );
                }
            };
            for hit in hits {
                let relative = match path_relative_to_root(&state.vault_root, &hit.path) {
                    Some(relative) if !relative.as_os_str().is_empty() => relative,
                    // A stale index row outside the vault must never become context.
                    _ => continue,
                };
                let Some((path, native_path)) = vault_relative_paths(&relative) else {
                    continue;
                };
                documents.push((path, native_path, hit.title, hit.snippet, 0.0));
            }
        }
        if used_hybrid_results {
            documents.truncate(5);
        }
    } else {
        let (results, in_scope) = match search_notebook_ask_sources(
            &state.vault_root,
            &input.notebook,
            &input.query,
            &sidecar,
        ) {
            Ok(results) => results,
            Err(error) => {
                return json_error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    &format!("retrieval failed: {error}"),
                );
            }
        };
        documents.extend(results.into_iter().map(|result| {
            (
                result.path,
                result.native_path,
                result.title,
                result.snippet,
                result.score,
            )
        }));
        scoped_paths = Some(in_scope);
    }

    let paths = documents
        .iter()
        .map(|(_, native_path, _, _, _)| native_path.clone())
        .collect::<Vec<_>>();
    let allowed = if role.is_admin() {
        paths.iter().cloned().collect()
    } else if let Some(username) = role.name() {
        acl_can_read_many(&state, username, &paths)
    } else {
        std::collections::HashSet::new()
    };
    // Retain ranked order while filtering. Denied documents cannot appear as
    // citations or fallback links.
    documents.retain(|(_, native_path, _, _, _)| allowed.contains(native_path));
    documents.truncate(MAX_AI_CONTEXT_DOCS);
    let read_paths = scoped_paths.map(|paths| {
        paths
            .into_iter()
            .filter(|path| allowed.contains(path))
            .collect::<Vec<_>>()
    });

    let mut events = Vec::with_capacity(12 + documents.len());
    for (tool_name, status) in [("search", "running"), ("search", "done")] {
        if let Err(error) = push_ai_ask_event(
            &mut events,
            AiAskEvent {
                event_type: "tool",
                text: None,
                path: None,
                title: None,
                snippet: None,
                score: None,
                tool_name: Some(tool_name),
                status: Some(status),
                citation_warnings: None,
                read_paths: None,
            },
        ) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
    }
    for (_, path, title, snippet, score) in &documents {
        if let Err(error) = push_ai_ask_event(
            &mut events,
            AiAskEvent {
                event_type: "citation",
                text: None,
                path: Some(path),
                title: Some(title),
                snippet: Some(snippet),
                score: (*score != 0.0).then_some(*score),
                tool_name: None,
                status: None,
                citation_warnings: None,
                read_paths: None,
            },
        ) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
    }
    for (event_type, text, tool_name, status) in [("tool", None, Some("llm"), Some("running"))] {
        if let Err(error) = push_ai_ask_event(
            &mut events,
            AiAskEvent {
                event_type,
                text,
                path: None,
                title: None,
                snippet: None,
                score: None,
                tool_name,
                status,
                citation_warnings: None,
                read_paths: None,
            },
        ) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
    }
    if configured_ollama.is_none() {
        if let Err(error) = push_ai_ask_event(
            &mut events,
            AiAskEvent {
                event_type: "answer",
                text: Some(
                    "⚠️ **AI feature not configured.**\n\nSet your Ollama endpoint in Settings → AI.\n\nHere are the most relevant search results from your vault:\n\n",
                ),
                path: None,
                title: None,
                snippet: None,
                score: None,
                tool_name: None,
                status: None,
                citation_warnings: None,
                read_paths: None,
            },
        ) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
        for (_, path, _, _, _) in documents.iter().take(3) {
            let answer = format!("- [[{path}]]\n");
            if let Err(error) = push_ai_ask_event(
                &mut events,
                AiAskEvent {
                    event_type: "answer",
                    text: Some(&answer),
                    path: None,
                    title: None,
                    snippet: None,
                    score: None,
                    tool_name: None,
                    status: None,
                    citation_warnings: None,
                    read_paths: None,
                },
            ) {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
            }
        }
    }
    if configured_ollama.is_none() {
        for (event_type, tool_name, status) in
            [("tool", Some("llm"), Some("done")), ("done", None, None)]
        {
            let is_done = event_type == "done";
            if let Err(error) = push_ai_ask_event(
                &mut events,
                AiAskEvent {
                    event_type,
                    text: None,
                    path: None,
                    title: None,
                    snippet: None,
                    score: None,
                    tool_name,
                    status,
                    citation_warnings: None,
                    read_paths: if is_done {
                        read_paths.as_deref().filter(|paths| !paths.is_empty())
                    } else {
                        None
                    },
                },
            ) {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
            }
        }
    }

    let (sender, receiver) = mpsc::channel(2);
    let ask_prompt = configured_ollama
        .as_ref()
        .map(|_| build_ai_ask_prompt(&config.language, &input.query, &documents));
    let model = if configured_ollama.is_some() {
        match symdesk_core::config::environment_value("SYMDESK_OLLAMA_MODEL") {
            Ok(value) => value,
            Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
        }
    } else {
        None
    }
    .filter(|model| !model.is_empty())
    .unwrap_or_else(|| "llama3.2".to_owned());
    let secrets = ai_secret_values(&state, &config);
    tokio::spawn(async move {
        for event in events {
            if sender.send(Ok(event)).await.is_err() {
                break;
            }
        }
        let (Some(endpoint), Some(prompt)) = (configured_ollama, ask_prompt) else {
            return;
        };
        let mut answer_capture = Some(String::new());
        match stream_ollama(
            &endpoint,
            &model,
            &prompt,
            &sender,
            AI_PROVIDER_TIMEOUT,
            &mut answer_capture,
            true,
        )
        .await
        {
            Ok(true) => {}
            Ok(false) => return,
            Err(error) => {
                let message = format!(
                    "⚠️ Request failed: {}\n",
                    redact_ai_secrets(&secrets, &error.to_string())
                );
                if let Some(answer) = answer_capture.as_mut() {
                    answer.push_str(&message);
                }
                if !send_ai_ask_answer(&sender, &message).await {
                    return;
                }
            }
        }
        let answer = answer_capture.unwrap_or_default();
        let citation_warnings = if notebook_scoped {
            check_citation_warnings(&answer, read_paths.as_deref().unwrap_or_default())
        } else {
            Vec::new()
        };
        for (event_type, tool_name, status) in
            [("tool", Some("llm"), Some("done")), ("done", None, None)]
        {
            let is_done = event_type == "done";
            let mut terminal = Vec::with_capacity(1);
            if push_ai_ask_event(
                &mut terminal,
                AiAskEvent {
                    event_type,
                    text: None,
                    path: None,
                    title: None,
                    snippet: None,
                    score: None,
                    tool_name,
                    status,
                    citation_warnings: if is_done && !citation_warnings.is_empty() {
                        Some(&citation_warnings)
                    } else {
                        None
                    },
                    read_paths: if is_done {
                        read_paths.as_deref().filter(|paths| !paths.is_empty())
                    } else {
                        None
                    },
                },
            )
            .is_err()
            {
                return;
            }
            let Some(event) = terminal.pop() else {
                return;
            };
            if sender.send(Ok(event)).await.is_err() {
                return;
            }
        }
    });
    let mut response = Response::new(Body::from_stream(CommandBodyStream(receiver)));
    *response.status_mut() = StatusCode::OK;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/x-ndjson"),
    );
    response
}

fn push_ai_ask_event(events: &mut Vec<Bytes>, event: AiAskEvent<'_>) -> Result<(), String> {
    let encoded = serde_json::to_string(&event).map_err(|error| error.to_string())?;
    // Match encoding/json's default HTML-safe escaping for NDJSON strings.
    let encoded = encoded
        .replace('&', "\\u0026")
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
        .replace('\u{2028}', "\\u2028")
        .replace('\u{2029}', "\\u2029");
    let mut bytes = encoded.into_bytes();
    bytes.push(b'\n');
    events.push(Bytes::from(bytes));
    Ok(())
}

fn ai_ask_provider_is_unconfigured(config: &symdesk_core::config::Config) -> bool {
    matches!(config.llm_provider.as_str(), "" | "ollama" | "openai") && config.ollama_url.is_empty()
}

async fn read_ai_request_body(body: Body, limit: usize) -> Result<Vec<u8>, AiBodyReadError> {
    read_ai_request_body_with_timeout(body, limit, READ_TIMEOUT).await
}

async fn read_ai_request_body_with_timeout(
    body: Body,
    limit: usize,
    timeout: Duration,
) -> Result<Vec<u8>, AiBodyReadError> {
    match tokio::time::timeout(timeout, read_capped_body(body, limit)).await {
        Ok(Ok(body)) => Ok(body),
        Ok(Err(error)) => Err(AiBodyReadError::Invalid(error)),
        Err(_) => Err(AiBodyReadError::Timeout),
    }
}

fn check_citation_warnings(content: &str, read_paths: &[String]) -> Vec<AiCitationWarning> {
    let read = read_paths
        .iter()
        .filter_map(|path| ask_citation_path_key(path))
        .collect::<std::collections::HashSet<_>>();
    let mut candidates = Vec::new();
    let body_start = scan_ask_citation_frontmatter(content, &mut candidates);
    scan_ask_citation_body(content, body_start, &mut candidates);

    let mut seen = std::collections::HashSet::new();
    candidates
        .into_iter()
        .filter_map(|(path, line)| {
            let key = ask_citation_path_key(&path)?;
            if read.contains(&key) || !seen.insert(key) {
                return None;
            }
            Some(AiCitationWarning {
                path,
                line: Some(line),
            })
        })
        .collect()
}

fn scan_ask_citation_frontmatter(content: &str, candidates: &mut Vec<(String, usize)>) -> usize {
    let lines = content.splitn(202, '\n').collect::<Vec<_>>();
    if lines.first().is_none_or(|line| line.trim() != "---") {
        return 0;
    }
    let mut in_source_block = false;
    for (index, line) in lines.iter().enumerate().take(201).skip(1) {
        if line.trim() == "---" {
            return index + 1;
        }
        if let Some((key, value)) = line.trim().split_once(':') {
            in_source_block = is_ask_citation_source_key(key);
            if in_source_block {
                append_ask_citation_candidates(candidates, value, index + 1, false);
            }
        } else if in_source_block && line.trim().contains("[[") {
            append_ask_citation_candidates(candidates, line, index + 1, false);
        }
    }
    0
}

fn scan_ask_citation_body(
    content: &str,
    body_start_line: usize,
    candidates: &mut Vec<(String, usize)>,
) {
    let mut in_source_heading = false;
    let mut in_table = false;
    let mut citation_column = None;
    let mut scanned = 0;
    for (absolute_line, raw_line) in content.split('\n').enumerate() {
        if absolute_line < body_start_line {
            continue;
        }
        if scanned >= 4000 {
            break;
        }
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if line.len() > (1 << 20) {
            break;
        }
        scanned += 1;
        let line_number = absolute_line + 1;
        if is_ask_markdown_heading(line) {
            in_source_heading = is_ask_citation_heading(line);
            in_table = false;
            citation_column = None;
            continue;
        }
        if in_source_heading {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if trimmed.starts_with('-') || trimmed.starts_with('*') {
                append_ask_citation_candidates(candidates, line, line_number, true);
                continue;
            }
            in_source_heading = false;
        }

        if line.contains('|') {
            let cells = ask_table_cells(line);
            if !in_table {
                citation_column = cells.iter().position(|cell| is_ask_citation_column(cell));
                in_table = citation_column.is_some();
                continue;
            }
            if is_ask_table_separator(line) {
                continue;
            }
            if let Some(column) = citation_column.filter(|column| *column < cells.len()) {
                append_ask_citation_candidates(candidates, cells[column], line_number, true);
            }
        } else {
            in_table = false;
            citation_column = None;
        }
    }
}

fn append_ask_citation_candidates(
    candidates: &mut Vec<(String, usize)>,
    text: &str,
    line: usize,
    documents_only: bool,
) {
    let mut remaining = text;
    while let Some(start) = remaining.find("[[") {
        let after_open = &remaining[start + 2..];
        let Some(end) = after_open.find("]]") else {
            return;
        };
        let mut target = after_open[..end].trim();
        if let Some(pipe) = target.find('|') {
            target = &target[..pipe];
        }
        if let Some(anchor) = target.find(['#', '^']) {
            target = &target[..anchor];
        }
        let target = target.trim();
        if !target.is_empty() && (!documents_only || looks_like_ask_document_reference(target)) {
            candidates.push((target.to_owned(), line));
        }
        remaining = &after_open[end + 2..];
    }
}

fn ask_citation_path_key(path: &str) -> Option<String> {
    let mut path = clean_ask_citation_path(path)?;
    let basename_start = path.rfind('/').map_or(0, |index| index + 1);
    let basename = &path[basename_start..];
    if let Some(dot) = basename.rfind('.').filter(|dot| *dot > 0) {
        path.truncate(basename_start + dot);
    }
    Some(path.to_lowercase())
}

fn clean_ask_citation_path(path: &str) -> Option<String> {
    let path = path.trim().strip_prefix("./").unwrap_or(path.trim());
    if path.is_empty() || path.contains(['\r', '\n']) || path.contains("://") {
        return None;
    }
    let path = path.to_owned();
    let absolute = path.starts_with('/');
    let mut components: Vec<&str> = Vec::new();
    for component in path.split('/') {
        match component {
            "" | "." => {}
            ".." if components.last().is_some_and(|previous| *previous != "..") => {
                components.pop();
            }
            ".." if !absolute => components.push(component),
            ".." => return None,
            value => components.push(value),
        }
    }
    let mut cleaned = components.join("/");
    if absolute {
        cleaned.insert(0, '/');
    }
    if cleaned.is_empty() {
        cleaned.push('.');
    }
    if cleaned == "." || cleaned == ".." || cleaned.starts_with("../") {
        return None;
    }
    Some(cleaned)
}

fn looks_like_ask_document_reference(path: &str) -> bool {
    const EXTENSIONS: &[&str] = &[
        ".csv",
        ".doc",
        ".docx",
        ".eml",
        ".md",
        ".markdown",
        ".odt",
        ".pdf",
        ".ppt",
        ".pptx",
        ".rtf",
        ".txt",
        ".xls",
        ".xlsx",
    ];
    const WORDS: &[&str] = &[
        "interview",
        "notiz",
        "note",
        "meeting",
        "bericht",
        "report",
        "use case",
        "use-case",
        "protokoll",
        "document",
        "dokument",
        "briefing",
        "memo",
        "synthese",
    ];
    let basename = path.rsplit('/').next().unwrap_or(path);
    let has_extension = basename
        .rfind('.')
        .filter(|dot| *dot > 0)
        .is_some_and(|dot| EXTENSIONS.contains(&basename[dot..].to_lowercase().as_str()));
    has_extension || {
        let lower = path.to_lowercase();
        WORDS.iter().any(|word| lower.contains(word))
    }
}

fn is_ask_citation_source_key(key: &str) -> bool {
    matches!(
        key.trim().to_lowercase().as_str(),
        "quelle"
            | "quellen"
            | "source"
            | "sources"
            | "referenz"
            | "referenzen"
            | "reference"
            | "references"
    )
}

fn is_ask_markdown_heading(line: &str) -> bool {
    let trimmed = line.trim_start_matches([' ', '\t']);
    let level = trimmed.bytes().take_while(|byte| *byte == b'#').count();
    level > 0 && level < trimmed.len() && matches!(trimmed.as_bytes()[level], b' ' | b'\t')
}

fn is_ask_citation_heading(line: &str) -> bool {
    let title = line.trim().trim_start_matches('#').trim().to_lowercase();
    matches!(
        title.as_str(),
        "quelle"
            | "quellen"
            | "source"
            | "sources"
            | "referenz"
            | "referenzen"
            | "reference"
            | "references"
    )
}

fn is_ask_citation_column(cell: &str) -> bool {
    [
        "gesprächspartner",
        "gespraechspartner",
        "interview",
        "quelle",
        "source",
        "verfasser",
        "author",
        "speaker",
        "sprecher",
        "befragter",
        "zitat",
        "citation",
    ]
    .iter()
    .any(|word| cell.to_lowercase().contains(word))
}

fn ask_table_cells(line: &str) -> Vec<&str> {
    let mut parts = line.split('|').collect::<Vec<_>>();
    if parts.first().is_some_and(|part| part.trim().is_empty()) {
        parts.remove(0);
    }
    if parts.last().is_some_and(|part| part.trim().is_empty()) {
        parts.pop();
    }
    parts.into_iter().map(str::trim).collect()
}

fn is_ask_table_separator(line: &str) -> bool {
    let cells = ask_table_cells(line);
    !cells.is_empty()
        && cells.iter().all(|cell| {
            let trimmed = cell.trim_matches(['-', ':']);
            trimmed.trim().is_empty()
        })
}

fn hybrid_ask_document(
    vault_root: &Path,
    sources: &[symdesk_index::SearchSource],
    query: &str,
    result: symdesk_index::RetrievalHybridSearchResult,
    sidecar: &Sidecar,
) -> Option<(String, String, String, String, f64)> {
    let raw_path = PathBuf::from(&result.chunk.document_path);
    let resolved = if raw_path.is_absolute() {
        raw_path.canonicalize().ok()?
    } else {
        vault_root.join(&raw_path).canonicalize().ok()?
    };
    if !resolved.is_file() {
        return None;
    }
    let vault_root = vault_root.canonicalize().ok()?;
    let mut allowed_roots = vec![(vault_root.clone(), false)];
    for source in sources {
        if let Ok(root) = PathBuf::from(&source.path).canonicalize()
            && !allowed_roots.iter().any(|(existing, _)| *existing == root)
        {
            allowed_roots.push((root, true));
        }
    }
    let (root, external) = allowed_roots
        .iter()
        .find(|(root, _)| resolved.starts_with(root))?;
    let display_path = if *external {
        resolved.to_string_lossy().into_owned()
    } else {
        let relative = resolved.strip_prefix(root).ok()?;
        vault_relative_paths(relative)?.0
    };
    let native_path = if *external {
        resolved.to_string_lossy().into_owned()
    } else {
        vault_relative_paths(resolved.strip_prefix(root).ok()?)?.1
    };
    let title = sidecar
        .get_title(&raw_path.to_string_lossy())
        .or_else(|_| sidecar.get_title(&resolved.to_string_lossy()))
        .unwrap_or_else(|_| {
            raw_path
                .file_stem()
                .and_then(|value| value.to_str())
                .unwrap_or_default()
                .to_owned()
        });
    let snippet =
        symdesk_vault::strip_search_metadata(&go_search_snippet(&result.chunk.content, &[query]));
    Some((
        display_path,
        native_path,
        title,
        snippet,
        f64::from(result.rrf_score),
    ))
}

fn path_relative_to_root(root: &Path, path: &str) -> Option<PathBuf> {
    Path::new(path)
        .strip_prefix(root)
        .ok()
        .map(Path::to_path_buf)
        .and_then(safe_vault_relative_path)
}

fn safe_vault_relative_path(path: PathBuf) -> Option<PathBuf> {
    (!path.as_os_str().is_empty()
        && path
            .components()
            .all(|component| matches!(component, Component::Normal(_))))
    .then_some(path)
}

// Go emits slash-form vault references for scope checks, citations and prompts
// on every platform. Keep both projection keys in that same notation.
// Callers must first prove that `path` is relative to the vault root.
fn vault_relative_paths(path: &Path) -> Option<(String, String)> {
    let parts = path
        .components()
        .map(|component| match component {
            Component::Normal(part) => part.to_str(),
            _ => None,
        })
        .collect::<Option<Vec<_>>>()
        .filter(|parts| !parts.is_empty())?;
    let reference = parts.join("/");
    Some((reference.clone(), reference))
}

// Both Go notebook source references and matched search keys use slash paths.
// A matched source must not be appended again as a fallback citation.
fn notebook_source_was_matched(
    source_path: &str,
    matched_native_paths: &std::collections::HashSet<String>,
) -> bool {
    matched_native_paths.contains(source_path)
}

fn load_ai_transform_config() -> Result<symdesk_core::config::Config, String> {
    let environment = symdesk_core::config::environment_snapshot()?;
    let path = PathBuf::from(symdesk_core::config::global_path(&environment));
    let input = match fs::read_to_string(path) {
        Ok(input) => Some(input),
        Err(error) if error.kind() == io::ErrorKind::NotFound => None,
        Err(error) => return Err(format!("failed to read config file: {error}")),
    };
    symdesk_core::config::load(input.as_deref(), &environment)
}

fn ai_transform_config_or_default(
    config: Result<symdesk_core::config::Config, String>,
) -> Result<symdesk_core::config::Config, String> {
    match config {
        Ok(config) => Ok(config),
        Err(error) if error.starts_with("environment variable ") => Err(error),
        Err(_) => Ok(symdesk_core::config::Config::default()),
    }
}

fn ai_transform_fallback_text(config: &symdesk_core::config::Config) -> Option<&'static str> {
    match config.llm_provider.as_str() {
        "" | "ollama" if config.ollama_url.is_empty() => Some(
            "⚠️ **AI feature not configured.**\n\nSet your Ollama endpoint in Settings → AI.\n",
        ),
        "anthropic" if !config.has_api_key() => Some(
            "⚠️ **AI feature not configured.**\n\nAnthropic API key could not be resolved (missing secret via symvault or environment variable).\n",
        ),
        _ => None,
    }
}

async fn handle_command_validation(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
) -> Response {
    let request =
        match tokio::time::timeout(READ_TIMEOUT, read_command_request(request.into_body())).await {
            Ok(Ok(request)) => request,
            // Go limits the body reader to `limit+1` bytes, so an oversized
            // body surfaces as a truncated JSON document.
            Ok(Err(CommandBodyError::TooLarge)) => {
                return json_error(StatusCode::BAD_REQUEST, "invalid JSON: unexpected EOF");
            }
            Ok(Err(CommandBodyError::Malformed(message))) => {
                return json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {message}"));
            }
            Ok(Err(CommandBodyError::Read)) => {
                return json_error(StatusCode::BAD_REQUEST, "invalid JSON: unexpected EOF");
            }
            Err(_) => return json_error(StatusCode::REQUEST_TIMEOUT, "request timed out"),
        };
    let arguments = request.arguments.unwrap_or_default();
    let stdin = request.stdin.unwrap_or_default();
    if let Some(message) = validate_remote_command(&arguments) {
        return json_response(StatusCode::FORBIDDEN, json!({"error": message}));
    }
    if matches!(
        arguments.first().map(String::as_str),
        Some("ask" | "transform")
    ) {
        return stream_remote_command(&state, &arguments, &stdin).await;
    }
    execute_remote_command(&state, &arguments, &stdin).await
}

struct CommandBodyStream(mpsc::Receiver<Result<Bytes, io::Error>>);

impl Stream for CommandBodyStream {
    type Item = Result<Bytes, io::Error>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.0.poll_recv(context)
    }
}

async fn stream_remote_command(state: &AppState, arguments: &[String], stdin: &str) -> Response {
    let executable = match std::env::current_exe() {
        Ok(executable) => executable,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let mut args = arguments.to_vec();
    if !args.iter().any(|argument| argument == "--json") {
        args.push("--json".to_owned());
    }
    args.push("--vault".to_owned());
    args.push(state.vault_root.to_string_lossy().into_owned());
    let mut command = TokioCommand::new(executable);
    command
        .args(args)
        .env_clear()
        .envs(filtered_subprocess_env(
            std::env::vars_os(),
            &state.vault_root,
        ))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let (Some(stdout), Some(stderr), stdin_pipe) =
        (child.stdout.take(), child.stderr.take(), child.stdin.take())
    else {
        let _ = child.kill().await;
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to capture command streams",
        );
    };

    let (sender, receiver) = mpsc::channel(1);
    let stdin = stdin.as_bytes().to_vec();
    tokio::spawn(async move {
        let stderr_task = tokio::spawn(read_command_pipe(stderr, MAX_COMMAND_STDERR_BYTES));
        let stdin_task = tokio::spawn(async move { write_command_stdin(stdin_pipe, &stdin).await });
        let relay = relay_command_ndjson(stdout, &sender, &mut child, MAX_COMMAND_OUTPUT_BYTES);
        let relay_result = tokio::time::timeout(COMMAND_TIMEOUT, relay).await;
        match relay_result {
            Ok(Ok(Some(status))) => {
                let stderr = stderr_task
                    .await
                    .ok()
                    .and_then(Result::ok)
                    .map(|(bytes, _)| bytes)
                    .unwrap_or_default();
                let stdin_result = stdin_task.await.ok().and_then(Result::ok);
                let message = if !status.success() {
                    let text = String::from_utf8_lossy(&stderr).trim().to_owned();
                    if text.is_empty() {
                        status
                            .code()
                            .map(|code| format!("exit status {code}"))
                            .unwrap_or_else(|| "signal: killed".to_owned())
                    } else {
                        text
                    }
                } else if stdin_result.is_none() {
                    "failed to write command input".to_owned()
                } else {
                    String::new()
                };
                if !message.is_empty() {
                    let _ = send_command_error(&sender, &message).await;
                }
            }
            Ok(Ok(None)) => {}
            Ok(Err(error)) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                let _ = send_command_error(&sender, &error.to_string()).await;
            }
            Err(_) => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                let _ = send_command_error(&sender, "signal: killed").await;
            }
        }
    });
    let mut response = Response::new(Body::from_stream(CommandBodyStream(receiver)));
    *response.status_mut() = StatusCode::OK;
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/x-ndjson"),
    );
    response
}

async fn relay_command_ndjson<R: AsyncRead + Unpin>(
    stdout: R,
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    child: &mut tokio::process::Child,
    output_limit: usize,
) -> io::Result<Option<std::process::ExitStatus>> {
    let mut reader = tokio::io::BufReader::new(stdout);
    let mut written = 0_usize;
    let mut line = Vec::new();
    loop {
        line.clear();
        let read = tokio::select! {
            biased;
            _ = sender.closed() => {
                let _ = child.kill().await;
                let _ = child.wait().await;
                return Ok(None);
            }
            read = read_limited_line(&mut reader, &mut line, output_limit - written + 1) => read?,
        };
        if read == 0 {
            break;
        }
        if line.len() > output_limit - written {
            let _ = child.kill().await;
            // Go drains stdout after killing to allow the process to finish cleanly.
            let mut discard = [0_u8; 16 << 10];
            while reader.read(&mut discard).await? != 0 {}
            let _ = child.wait().await;
            send_command_error(sender, "command output exceeded 32 MiB").await?;
            return Ok(None);
        }
        written += line.len();
        if sender
            .send(Ok(Bytes::copy_from_slice(&line)))
            .await
            .is_err()
        {
            let _ = child.kill().await;
            let _ = child.wait().await;
            return Ok(None);
        }
    }
    child.wait().await.map(Some)
}

async fn read_limited_line<R: AsyncBufRead + Unpin>(
    reader: &mut R,
    line: &mut Vec<u8>,
    limit: usize,
) -> io::Result<usize> {
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return Ok(line.len());
        }
        let newline = available.iter().position(|byte| *byte == b'\n');
        let count = newline.map_or(available.len(), |index| index + 1);
        let keep = count.min(limit.saturating_sub(line.len()));
        line.extend_from_slice(&available[..keep]);
        reader.consume(count);
        if keep < count || newline.is_some() {
            return Ok(line.len());
        }
    }
}

async fn send_command_error(
    sender: &mpsc::Sender<Result<Bytes, io::Error>>,
    message: &str,
) -> Result<(), io::Error> {
    let mut event = serde_json::to_vec(&json!({"type": "error", "message": message}))
        .map_err(io::Error::other)?;
    event.push(b'\n');
    sender
        .send(Ok(Bytes::from(event)))
        .await
        .map_err(|_| io::Error::new(io::ErrorKind::BrokenPipe, "client disconnected"))
}

enum CommandBodyError {
    TooLarge,
    Malformed(String),
    Read,
}

async fn read_command_request(body: Body) -> Result<RemoteCommandRequest, CommandBodyError> {
    let mut chunks = body.into_data_stream();
    let mut bytes = Vec::with_capacity(4096);
    loop {
        let next = poll_fn(|context| Pin::new(&mut chunks).poll_next(context)).await;
        let Some(next) = next else {
            return parse_command_request(&bytes).map_err(|error| {
                CommandBodyError::Malformed(match error {
                    CommandParseError::Incomplete if bytes.iter().all(u8::is_ascii_whitespace) => {
                        "EOF".to_owned()
                    }
                    CommandParseError::Incomplete => "unexpected EOF".to_owned(),
                    CommandParseError::Go(message) => message,
                })
            });
        };
        let chunk = next.map_err(|_| CommandBodyError::Read)?;
        let available = MAX_COMMAND_BODY_BYTES.saturating_sub(bytes.len());
        bytes.extend_from_slice(&chunk[..chunk.len().min(available)]);
        match parse_command_request(&bytes) {
            Ok(request) => {
                // Go's HTTP server drains a bounded amount of unread request
                // data after the handler returns. Keep the same allowance so
                // an early response to a valid JSON prefix does not reset an
                // in-flight client upload immediately.
                tokio::spawn(async move {
                    let _ = tokio::time::timeout(READ_TIMEOUT, async move {
                        let mut drained = 0;
                        while drained < MAX_COMMAND_DRAIN_BYTES {
                            let next =
                                poll_fn(|context| Pin::new(&mut chunks).poll_next(context)).await;
                            match next {
                                Some(Ok(chunk)) => {
                                    drained += chunk.len().min(MAX_COMMAND_DRAIN_BYTES - drained);
                                }
                                Some(Err(_)) | None => break,
                            }
                        }
                    })
                    .await;
                });
                return Ok(request);
            }
            Err(CommandParseError::Incomplete) if bytes.len() < MAX_COMMAND_BODY_BYTES => {}
            Err(CommandParseError::Incomplete) => {
                return Err(CommandBodyError::TooLarge);
            }
            Err(CommandParseError::Go(message)) => {
                return Err(CommandBodyError::Malformed(message));
            }
        }
        if chunk.len() > available {
            return Err(CommandBodyError::TooLarge);
        }
    }
}

/// Mirrors Go's `json.Decoder` with `DisallowUnknownFields` for
/// `selfhost.commandRequest`: first JSON value only (trailing data is
/// ignored), case-insensitive keys, last duplicate wins, `null` is a no-op
/// and the first saved type/unknown-field error is reported.
fn parse_command_request(body: &[u8]) -> Result<RemoteCommandRequest, CommandParseError> {
    match go_json::decode(&go_json::COMMAND, body) {
        Ok(decoded) => Ok(RemoteCommandRequest {
            arguments: decoded.list("arguments"),
            stdin: decoded.is_set("stdin").then(|| decoded.text("stdin")),
        }),
        Err(go_json::Failure::Empty | go_json::Failure::Incomplete) => {
            Err(CommandParseError::Incomplete)
        }
        Err(go_json::Failure::Message(message)) => Err(CommandParseError::Go(message)),
    }
}

fn validate_remote_command(args: &[String]) -> Option<String> {
    if args.is_empty() {
        return Some("command is required".to_owned());
    }
    if args.iter().any(|arg| {
        let lower = arg.to_ascii_lowercase();
        lower == "--vault"
            || lower.starts_with("--vault=")
            || lower == "--output"
            || lower.starts_with("--output=")
    }) {
        return Some("server-controlled path flags are not allowed".to_owned());
    }
    // Go `allowedRemoteCommands`: an entry that lists the empty subcommand
    // accepts every argument vector after its name (`history nope` and
    // `search export x` pass validation and fail inside the command).
    let subcommand = args
        .get(1)
        .filter(|argument| !argument.starts_with('-'))
        .map(String::as_str)
        .unwrap_or("");
    let available = match args[0].as_str() {
        "doctor" | "ls" | "search" | "backlinks" | "graph" | "similar" | "duplicates"
        | "transform" | "ask" | "history" | "restore" => return None,
        "note" => matches!(subcommand, "new" | "move" | "delete" | "daily"),
        "paperless" => subcommand == "import",
        "props" => matches!(subcommand, "get" | "edit"),
        "relations" => subcommand == "inverse",
        "views" => matches!(
            subcommand,
            "list" | "get" | "save" | "delete" | "new-entry" | "siblings" | "exec"
        ),
        "docs" => matches!(subcommand, "list" | "review"),
        "doc" => matches!(
            subcommand,
            "status" | "due" | "type" | "correspondent" | "tag" | "asn"
        ),
        "tags" => matches!(subcommand, "rename" | "merge" | "delete"),
        "conflict" => subcommand == "resolve",
        "trash" => matches!(subcommand, "list" | "restore" | "delete"),
        _ => return Some(format!("command {:?} is not available remotely", args[0])),
    };
    if !available {
        return Some(format!(
            "subcommand {:?} is not available remotely",
            subcommand
        ));
    }
    None
}

/// Names that carry credentials. Both spellings are stripped before a remote
/// command child is spawned, including renamed secrets from N3/N2b.
fn is_secret_env(key: &OsStr) -> bool {
    let Some(name) = key.to_str() else {
        return false;
    };
    let Some(suffix) = [
        "SYMDESK_",
        "SYMAIRA_",
        "SYMBRAIN_",
        "SYMAIRA_AGENTS_",
    ]
    .into_iter()
    .filter_map(|prefix| name.strip_prefix(prefix))
    .next()
    else {
        return false;
    };
    suffix.ends_with("_TOKEN")
        || suffix.ends_with("_API_KEY")
        || suffix.ends_with("_PASSPHRASE")
        || suffix.ends_with("_SECRET")
        || suffix.ends_with("_DSN")
        || suffix == "JWT"
}

fn filtered_subprocess_env<I>(parent: I, vault_root: &Path) -> Vec<(OsString, OsString)>
where
    I: IntoIterator<Item = (OsString, OsString)>,
{
    let sidecar = vault_root.join(".symdesk/server/sidecar.db").into_os_string();
    let mut environment: Vec<_> = parent
        .into_iter()
        .filter(|(key, _)| {
            !is_secret_env(key)
                && key != OsStr::new("SYMDESK_SIDECAR")
                && key != OsStr::new("SYMAIRA_SIDECAR")
        })
        .collect();
    // Force both spellings: the child may be a frozen binary (old name) or
    // the unified one (new name), and an inherited override must not win.
    environment.push((OsString::from("SYMDESK_SIDECAR"), sidecar.clone()));
    environment.push((OsString::from("SYMAIRA_SIDECAR"), sidecar));
    environment
}

async fn execute_remote_command(state: &AppState, arguments: &[String], stdin: &str) -> Response {
    let executable = match std::env::current_exe() {
        Ok(executable) => executable,
        Err(error) => {
            return json_error(StatusCode::UNPROCESSABLE_ENTITY, &error.to_string());
        }
    };
    let mut args = arguments.to_vec();
    if !args.iter().any(|argument| argument == "--json") {
        args.push("--json".to_owned());
    }
    args.push("--vault".to_owned());
    args.push(state.vault_root.to_string_lossy().into_owned());

    let mut command = TokioCommand::new(executable);
    command
        .args(args)
        .env_clear()
        .envs(filtered_subprocess_env(
            std::env::vars_os(),
            &state.vault_root,
        ))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(error) => {
            return json_error(StatusCode::UNPROCESSABLE_ENTITY, &error.to_string());
        }
    };
    let Some(stdout) = child.stdout.take() else {
        let _ = child.kill().await;
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to capture command output",
        );
    };
    let Some(stderr) = child.stderr.take() else {
        let _ = child.kill().await;
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to capture command errors",
        );
    };
    let stdin_pipe = child.stdin.take();

    let process = async {
        let (stdout, stderr, stdin_result, status) = tokio::join!(
            read_command_pipe(stdout, MAX_COMMAND_OUTPUT_BYTES),
            read_command_pipe(stderr, MAX_COMMAND_STDERR_BYTES),
            write_command_stdin(stdin_pipe, stdin.as_bytes()),
            child.wait(),
        );
        let (stdout, stdout_overflow) = stdout?;
        let (stderr, _) = stderr?;
        stdin_result?;
        let status = status?;
        Ok::<_, io::Error>((stdout, stdout_overflow, stderr, status))
    };
    let captured = match tokio::time::timeout(COMMAND_TIMEOUT, process).await {
        Ok(Ok(captured)) => captured,
        Ok(Err(error)) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            return json_error(StatusCode::UNPROCESSABLE_ENTITY, &error.to_string());
        }
        Err(_) => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            return json_error(StatusCode::UNPROCESSABLE_ENTITY, "signal: killed");
        }
    };
    let (stdout, stdout_overflow, stderr, status) = captured;
    if stdout_overflow {
        return json_error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "command output exceeded 32 MiB",
        );
    }
    if !status.success() {
        let message = String::from_utf8_lossy(&stderr).trim().to_owned();
        if message.is_empty() {
            let message = status
                .code()
                .map(|code| format!("exit status {code}"))
                .unwrap_or_else(|| "signal: killed".to_owned());
            return json_error(StatusCode::UNPROCESSABLE_ENTITY, &message);
        }
        return json_error(StatusCode::UNPROCESSABLE_ENTITY, &message);
    }
    bytes_response(
        StatusCode::OK,
        vec![
            (header::CONTENT_TYPE, "application/json".to_owned()),
            (header::CONTENT_LENGTH, stdout.len().to_string()),
        ],
        stdout,
    )
}

async fn read_command_pipe<R: AsyncRead + Unpin>(
    mut reader: R,
    limit: usize,
) -> io::Result<(Vec<u8>, bool)> {
    let mut output = Vec::with_capacity(limit.min(64 << 10));
    let mut chunk = [0u8; 16 << 10];
    let mut overflow = false;
    loop {
        let read = reader.read(&mut chunk).await?;
        if read == 0 {
            break;
        }
        let keep = read.min(limit.saturating_sub(output.len()));
        output.extend_from_slice(&chunk[..keep]);
        overflow |= keep < read;
    }
    Ok((output, overflow))
}

async fn write_command_stdin(
    stdin: Option<tokio::process::ChildStdin>,
    contents: &[u8],
) -> io::Result<()> {
    if let Some(mut stdin) = stdin {
        stdin.write_all(contents).await?;
    }
    Ok(())
}

// Apply Go's per-user document ACLs to authenticated non-admin principals,
// including the synthetic legacy "worker" account. A missing ACL is the Go
// public default; malformed configured policy fails closed as required by the
// repository security contract.
fn acl_can_read_many(
    state: &AppState,
    username: &str,
    paths: &[String],
) -> std::collections::HashSet<String> {
    let Ok(root) = open_current_root(state) else {
        return std::collections::HashSet::new();
    };
    let Ok(rules) = read_acl_file::<DocumentRule>(&root, ".symdesk/permissions.json") else {
        // Go's CanReadMany fails closed when permissions.json cannot be read.
        return std::collections::HashSet::new();
    };
    let groups =
        read_acl_file::<PermissionGroup>(&root, ".symdesk/groups.json").unwrap_or_default();
    paths
        .iter()
        .filter(|path| acl_allows(&rules, &groups, username, path, false))
        .cloned()
        .collect()
}

fn acl_can_access(state: &AppState, username: &str, path: &str, write: bool) -> bool {
    let Ok(root) = open_current_root(state) else {
        return false;
    };
    let rules = read_acl_file::<DocumentRule>(&root, ".symdesk/permissions.json");
    let Ok(rules) = rules else {
        // A present but unreadable or malformed ACL is configured policy and
        // must fail closed for every non-admin principal.
        return false;
    };
    let groups =
        read_acl_file::<PermissionGroup>(&root, ".symdesk/groups.json").unwrap_or_default();
    acl_allows(&rules, &groups, username, path, write)
}

fn read_acl_file<T: for<'de> Deserialize<'de>>(
    root: &cap_std::fs::Dir,
    path: &str,
) -> Result<Vec<T>, ()> {
    let mut file = match root.open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(_) => return Err(()),
    };
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).map_err(|_| ())?;
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    serde_json::from_slice(&bytes).map_err(|_| ())
}

fn acl_allows(
    rules: &[DocumentRule],
    groups: &[PermissionGroup],
    username: &str,
    path: &str,
    write: bool,
) -> bool {
    let rule = rules
        .iter()
        .find(|rule| rule.path == path)
        .or_else(|| rules.iter().find(|rule| rule.path == "*"));
    let Some(rule) = rule else {
        return true;
    };
    if rule.owner == username {
        return true;
    }
    let (users, group_names) = if write {
        (&rule.write_users, &rule.write_groups)
    } else {
        (&rule.read_users, &rule.read_groups)
    };
    users.iter().any(|user| user == username)
        || group_names.iter().any(|name| {
            groups.iter().any(|group| {
                group.name == *name && group.members.iter().any(|member| member == username)
            })
        })
}

fn validate_tokens(token: &str, worker_token: Option<&str>) -> Result<(), String> {
    if token.len() < 32 {
        return Err("server token must contain at least 32 characters".to_owned());
    }
    if let Some(worker_token) = worker_token {
        if worker_token.len() < 32 {
            return Err("worker token must contain at least 32 characters".to_owned());
        }
        if constant_time_equal(worker_token.as_bytes(), token.as_bytes()) {
            return Err("worker token must differ from the server token".to_owned());
        }
    }
    Ok(())
}

fn client_ip(request: &Request<Body>) -> String {
    request
        .extensions()
        .get::<axum::extract::ConnectInfo<SocketAddr>>()
        .map(|info| info.0.ip().to_string())
        .unwrap_or_default()
}

fn ai_rate_limit_response(state: &AppState, request: &Request<Body>) -> Option<Response> {
    let retry_after = state
        .auth_failures
        .lock()
        .ok()
        .and_then(|mut throttle| throttle.record_ai(&client_ip(request)));
    retry_after.map(|retry_after| {
        let mut response = json_error(
            StatusCode::TOO_MANY_REQUESTS,
            "too many AI requests — try again shortly",
        );
        response.headers_mut().insert(
            header::RETRY_AFTER,
            HeaderValue::from_str(&retry_after_seconds(retry_after).to_string())
                .unwrap_or_else(|_| HeaderValue::from_static("1")),
        );
        response
    })
}

impl AuthThrottle {
    fn record(&mut self, ip: &str) -> Option<Duration> {
        self.record_bucket(ip, false, false)
    }

    fn record_share(&mut self, ip: &str) -> Option<Duration> {
        self.record_bucket(ip, true, false)
    }

    fn record_ai(&mut self, ip: &str) -> Option<Duration> {
        self.record_bucket(ip, false, true)
    }

    fn record_bucket(&mut self, ip: &str, share: bool, ai: bool) -> Option<Duration> {
        let now = SystemTime::now();
        self.entries.retain(|_, failure| {
            now.duration_since(failure.last_seen)
                .map(|age| age <= Duration::from_secs(600))
                .unwrap_or(true)
        });
        if !self.entries.contains_key(ip)
            && self.entries.len() >= AUTH_MAX_ENTRIES
            && let Some(oldest) = self
                .entries
                .iter()
                .min_by_key(|(_, failure)| failure.last_seen)
                .map(|(key, _)| key.clone())
        {
            self.entries.remove(&oldest);
        }
        let failure = self
            .entries
            .entry(ip.to_owned())
            .or_insert_with(|| AuthFailure {
                auth: FailureBucket::default(),
                share: FailureBucket::default(),
                ai: FailureBucket::default(),
                last_seen: now,
            });
        failure.last_seen = now;
        let (window, max, block) = if share {
            (SHARE_WINDOW, SHARE_MAX, SHARE_BLOCK)
        } else if ai {
            (AI_WINDOW, AI_MAX, AI_BLOCK)
        } else {
            (AUTH_WINDOW, AUTH_MAX, AUTH_BLOCK)
        };
        let bucket = if share {
            &mut failure.share
        } else if ai {
            &mut failure.ai
        } else {
            &mut failure.auth
        };
        bucket.record(now, window, max, block)
    }
}

impl FailureBucket {
    fn record(
        &mut self,
        now: SystemTime,
        window: Duration,
        max: u32,
        block: Duration,
    ) -> Option<Duration> {
        if self.blocked_until > now {
            return Some(self.blocked_until.duration_since(now).unwrap_or_default());
        }
        if now
            .duration_since(self.window_start)
            .map(|age| age > window)
            .unwrap_or(true)
        {
            self.count = 0;
            self.window_start = now;
        }
        self.count = self.count.saturating_add(1);
        if self.count >= max {
            self.blocked_until = now + block;
            return Some(block);
        }
        None
    }
}

impl Default for FailureBucket {
    fn default() -> Self {
        Self {
            count: 0,
            window_start: UNIX_EPOCH,
            blocked_until: UNIX_EPOCH,
        }
    }
}

fn retry_after_seconds(duration: Duration) -> u64 {
    duration.as_secs() + u64::from(!duration.subsec_nanos().eq(&0))
}

async fn security_headers(request: Request<Body>, next: Next) -> Response {
    let mut response = next.run(request).await;
    let is_range_error = response.status() == StatusCode::RANGE_NOT_SATISFIABLE;
    let headers = response.headers_mut();
    headers.insert(
        header::X_CONTENT_TYPE_OPTIONS,
        HeaderValue::from_static("nosniff"),
    );
    headers.insert(
        header::REFERRER_POLICY,
        HeaderValue::from_static("no-referrer"),
    );
    if is_range_error {
        headers.remove(header::CACHE_CONTROL);
    } else {
        headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static("default-src 'none'; frame-ancestors 'none'"),
    );
    response
}

async fn normalize_method_not_allowed(request: Request<Body>, next: Next) -> Response {
    let path = request.uri().path().to_owned();
    let mut response = next.run(request).await;
    if response.status() == StatusCode::METHOD_NOT_ALLOWED {
        response.headers_mut().remove(header::CONTENT_TYPE);
        response.headers_mut().insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("text/plain; charset=utf-8"),
        );
        let allow = match path.as_str() {
            "/api/v1/files" => "GET, HEAD, PUT",
            "/api/v1/share" => "POST",
            "/api/v1/ingest"
            | "/api/v1/jobs/retry"
            | "/api/v1/command"
            | "/api/v1/worker/lease"
            | "/api/v1/worker/complete"
            | "/api/v1/worker/fail"
            | "/api/v1/ai/ask"
            | "/api/v1/ai/transform" => "POST",
            path if path.starts_with("/api/v1/share/") => "DELETE",
            _ => "GET, HEAD",
        };
        response
            .headers_mut()
            .insert(header::ALLOW, HeaderValue::from_static(allow));
        *response.body_mut() = Body::from(b"Method Not Allowed\n".to_vec());
    }
    response
}

async fn request_timeout(request: Request<Body>, next: Next) -> Response {
    let Some(timeout) = request_timeout_for(request.method(), request.uri().path()) else {
        return next.run(request).await;
    };
    let is_ai_stream = is_ai_stream_route(request.method(), request.uri().path());
    let deadline = tokio::time::Instant::now() + timeout;
    let response = match tokio::time::timeout_at(deadline, next.run(request)).await {
        Ok(response) => response,
        Err(_) => return json_error(StatusCode::REQUEST_TIMEOUT, "request timed out"),
    };
    if is_ai_stream {
        let (parts, body) = response.into_parts();
        let timed_body = ResponseDeadlineStream::new(body.into_data_stream(), deadline);
        Response::from_parts(parts, Body::from_stream(timed_body))
    } else {
        response
    }
}

fn is_ai_stream_route(method: &Method, path: &str) -> bool {
    *method == Method::POST && matches!(path, "/api/v1/ai/ask" | "/api/v1/ai/transform")
}

fn request_timeout_for(method: &Method, path: &str) -> Option<Duration> {
    if *method == Method::POST && path == "/api/v1/command" {
        return None;
    }
    if is_ai_stream_route(method, path) {
        // Go's HTTP server permits five minutes for the response write. Keep
        // the body read bounded separately by READ_TIMEOUT in each AI handler.
        return Some(HTTP_WRITE_TIMEOUT);
    }
    Some(READ_TIMEOUT)
}

struct ResponseDeadlineStream {
    inner: axum::body::BodyDataStream,
    deadline: Pin<Box<tokio::time::Sleep>>,
    finished: bool,
}

impl ResponseDeadlineStream {
    fn new(inner: axum::body::BodyDataStream, deadline: tokio::time::Instant) -> Self {
        Self {
            inner,
            deadline: Box::pin(tokio::time::sleep_until(deadline)),
            finished: false,
        }
    }
}

impl Stream for ResponseDeadlineStream {
    type Item = Result<Bytes, io::Error>;

    fn poll_next(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        let this = self.as_mut().get_mut();
        if this.finished {
            return Poll::Ready(None);
        }
        if std::future::Future::poll(this.deadline.as_mut(), context).is_ready() {
            this.finished = true;
            return Poll::Ready(Some(Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "HTTP response write timed out",
            ))));
        }
        match Pin::new(&mut this.inner).poll_next(context) {
            Poll::Ready(Some(Ok(bytes))) => Poll::Ready(Some(Ok(bytes))),
            Poll::Ready(Some(Err(error))) => {
                this.finished = true;
                Poll::Ready(Some(Err(io::Error::other(error.to_string()))))
            }
            Poll::Ready(None) => {
                this.finished = true;
                Poll::Ready(None)
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

async fn handle_health(method: Method) -> Response {
    let body = if method == Method::HEAD {
        Vec::new()
    } else {
        br#"{"status":"ok"}"#.to_vec()
    };
    bytes_response(
        StatusCode::OK,
        vec![
            (header::CONTENT_TYPE, "application/json".to_owned()),
            (header::CONTENT_LENGTH, "15".to_owned()),
        ],
        body,
    )
}

async fn handle_status(State(state): State<Arc<AppState>>) -> Response {
    json_response(
        StatusCode::OK,
        json!({
            "capabilities": ["snapshot", "files", "ingest", "remote_worker", "command"],
            "mode": "self_hosted",
            "schema_version": 1,
            "status": "ok",
            "version": state.version,
        }),
    )
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct ShareLink {
    #[serde(default)]
    id: String,
    #[serde(default)]
    path: String,
    #[serde(default)]
    created_by: String,
    #[serde(default = "go_zero_time")]
    created_at: String,
    #[serde(default = "go_zero_time")]
    expires_at: String,
    #[serde(default)]
    token_hash: String,
    #[serde(default, skip_serializing_if = "is_false")]
    expired: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    revoked_at: Option<String>,
}

struct CreateShareRequest {
    path: String,
    expiry: i64,
}

#[derive(Serialize)]
struct CreateShareResponse {
    id: String,
    token: String,
    path: String,
    created_at: String,
    expires_at: String,
    url: String,
}

async fn handle_create_share(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    body: Body,
) -> Response {
    if !role.has_role("user") && !role.is_admin() {
        return json_error(StatusCode::FORBIDDEN, "access denied");
    }
    let body = match to_bytes(body, MAX_SHARE_STORE_BYTES as usize).await {
        Ok(body) => body,
        Err(_) => return json_error(StatusCode::BAD_REQUEST, "invalid request body"),
    };
    let request = match go_json::decode(&go_json::SHARE_CREATE, &body) {
        Ok(decoded) => CreateShareRequest {
            path: decoded.text("path"),
            expiry: decoded.int("expiry"),
        },
        Err(_) => return json_error(StatusCode::BAD_REQUEST, "invalid request body"),
    };
    if request.path.is_empty() {
        return json_error(StatusCode::BAD_REQUEST, "path is required");
    }
    if request.path == ".symdesk" || request.path.starts_with(".symdesk/") {
        return json_error(
            StatusCode::BAD_REQUEST,
            "internal server files are not available through the document API",
        );
    }
    let relative = match confined_path(&state, &request.path) {
        Ok(path) => path,
        Err(_) => return json_error(StatusCode::BAD_REQUEST, "a vault-relative path is required"),
    };
    let normalized = request.path.trim();
    if normalized == "datasets" || normalized.starts_with("datasets/") {
        return json_error(
            StatusCode::FORBIDDEN,
            "dataset-backed content cannot be shared",
        );
    }
    if !(1..=168).contains(&request.expiry) {
        return json_error(
            StatusCode::BAD_REQUEST,
            "expiry must be between 1 and 168 hours",
        );
    }
    if !role.is_admin() {
        let Some(username) = role.name() else {
            return json_error(StatusCode::FORBIDDEN, "access denied");
        };
        if !acl_can_access(&state, username, &normalize_snapshot_path(&relative), false) {
            return json_error(StatusCode::FORBIDDEN, "access denied");
        }
    }

    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "document not found"),
    };
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let file = match root.open_with(&relative, &options) {
        Ok(file) => file,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "document not found"),
    };
    if !file.metadata().is_ok_and(|metadata| metadata.is_file()) {
        return json_error(StatusCode::NOT_FOUND, "document not found");
    }

    let _guard = match state.share_write.lock() {
        Ok(guard) => guard,
        Err(_) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "failed to create share link",
            );
        }
    };
    if create_parent_directories(&root, Path::new(".symdesk/server")).is_err() {
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to create share link",
        );
    }
    let mut links = match read_shares(&root) {
        Ok(links) => links,
        Err(()) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "failed to create share link",
            );
        }
    };
    let mut id_bytes = [0_u8; 12];
    let mut token_bytes = [0_u8; 32];
    if getrandom::fill(&mut id_bytes).is_err() || getrandom::fill(&mut token_bytes).is_err() {
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to create share link",
        );
    }
    let id = lowercase_hex(&id_bytes);
    let token = lowercase_hex(&token_bytes);
    let now = OffsetDateTime::now_utc();
    let created_at = now.format(&Rfc3339).unwrap_or_else(|_| go_zero_time());
    let expires_at = (now + time::Duration::hours(request.expiry))
        .format(&Rfc3339)
        .unwrap_or_else(|_| go_zero_time());
    links.push(ShareLink {
        id: id.clone(),
        path: relative.to_string_lossy().into_owned(),
        created_by: role.name().unwrap_or("admin").to_owned(),
        created_at: created_at.clone(),
        expires_at: expires_at.clone(),
        token_hash: symdesk_vault::sha256_hex(token.as_bytes()),
        expired: false,
        revoked_at: None,
    });
    let data = match serde_json::to_vec_pretty(&links) {
        Ok(data) => data,
        Err(_) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "failed to create share link",
            );
        }
    };
    if write_atomic_root(
        &root,
        Path::new(".symdesk/server/shares.json"),
        &data,
        0o600,
    )
    .is_err()
    {
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "failed to create share link",
        );
    }
    json_response(
        StatusCode::CREATED,
        CreateShareResponse {
            id,
            token: token.clone(),
            path: relative.to_string_lossy().into_owned(),
            created_at,
            expires_at,
            url: format!("/s/{token}"),
        },
    )
}

fn lowercase_hex(bytes: &[u8]) -> String {
    let mut hex = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(hex, "{byte:02x}");
    }
    hex
}

async fn handle_shares(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
) -> Response {
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let mut links = match read_shares(&root) {
        Ok(links) => links,
        Err(()) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "failed to list shares"),
    };
    if !role.is_admin() {
        let username = role.name().unwrap_or_default();
        links.retain(|link| link.created_by == username);
    }
    for link in &mut links {
        link.token_hash.clear();
    }
    links.reverse();
    json_response(StatusCode::OK, links)
}

async fn handle_access_share(
    State(state): State<Arc<AppState>>,
    AxumPath(token): AxumPath<String>,
    headers: HeaderMap,
    method: Method,
    request: Request<Body>,
) -> Response {
    if token.is_empty() {
        return json_error(StatusCode::NOT_FOUND, "not found");
    }
    let link = open_current_root(&state)
        .ok()
        .and_then(|root| read_shares(&root).ok())
        .and_then(|links| lookup_share(&links, &token).ok().cloned());
    let Some(link) = link else {
        return share_lookup_failure(&state, &request);
    };
    if is_dataset_share_path(&link.path) {
        return json_error(StatusCode::NOT_FOUND, "not found");
    }
    let relative = match confined_path(&state, &link.path) {
        Ok(relative) => relative,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "file not found"),
    };
    serve_vault_file(&state, &relative, &headers, method)
}

fn lookup_share<'a>(links: &'a [ShareLink], token: &str) -> Result<&'a ShareLink, ()> {
    for link in links {
        OffsetDateTime::parse(&link.created_at, &Rfc3339).map_err(|_| ())?;
        OffsetDateTime::parse(&link.expires_at, &Rfc3339).map_err(|_| ())?;
        if let Some(revoked_at) = link.revoked_at.as_deref() {
            OffsetDateTime::parse(revoked_at, &Rfc3339).map_err(|_| ())?;
        }
    }
    let target = symdesk_vault::sha256_hex(token.as_bytes());
    let now = OffsetDateTime::now_utc();
    for link in links {
        if !constant_time_equal(link.token_hash.as_bytes(), target.as_bytes()) {
            continue;
        }
        let expires_at = OffsetDateTime::parse(&link.expires_at, &Rfc3339).map_err(|_| ())?;
        if link.expired || now >= expires_at {
            return Err(());
        }
        return Ok(link);
    }
    Err(())
}

fn is_dataset_share_path(path: &str) -> bool {
    let path = path.trim();
    path == "datasets" || path.starts_with("datasets/")
}

fn share_lookup_failure(state: &AppState, request: &Request<Body>) -> Response {
    let retry_after = state
        .auth_failures
        .lock()
        .ok()
        .and_then(|mut throttle| throttle.record_share(&client_ip(request)));
    if let Some(retry_after) = retry_after {
        let mut response = json_error(
            StatusCode::TOO_MANY_REQUESTS,
            "too many share access attempts",
        );
        response.headers_mut().insert(
            header::RETRY_AFTER,
            HeaderValue::from_str(&retry_after_seconds(retry_after).to_string())
                .unwrap_or_else(|_| HeaderValue::from_static("1")),
        );
        return response;
    }
    json_error(StatusCode::NOT_FOUND, "not found")
}

/// Go `NewShareStore`: creates the server state directory and rewrites a store
/// that still carries plain-text `token` fields (a legacy format) without them.
/// A store that does not parse stops the server from starting.
fn initialise_share_store(vault_root: &Path) -> Result<(), String> {
    let wrap = |detail: String| format!("shares: shares: {detail}");
    let directory = vault_root.join(".symdesk/server");
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder
        .create(&directory)
        .map_err(|error| format!("shares: create config dir: {error}"))
        .map_err(|error| format!("shares: {error}"))?;
    let path = directory.join("shares.json");
    let data = match fs::read(&path) {
        Ok(data) => data,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(wrap(format!("read store: {error}"))),
    };
    symdesk_vault::go_json_validate_syntax(&data)
        .map_err(|message| wrap(format!("parse store: {message}")))?;
    let value: serde_json::Value =
        serde_json::from_slice(&data).map_err(|error| wrap(format!("parse store: {error}")))?;
    let items = match value {
        serde_json::Value::Null => return Ok(()),
        serde_json::Value::Array(items) => items,
        other => {
            let kind = match other {
                serde_json::Value::Bool(_) => "bool",
                serde_json::Value::Number(_) => "number",
                serde_json::Value::String(_) => "string",
                _ => "object",
            };
            return Err(wrap(format!(
                "parse store: json: cannot unmarshal {kind} into Go value of type []selfhost.ShareLink"
            )));
        }
    };
    let has_legacy_token = items.iter().any(|item| {
        item.as_object().is_some_and(|object| {
            object.iter().any(|(key, value)| {
                key.eq_ignore_ascii_case("token")
                    && value.as_str().is_some_and(|text| !text.is_empty())
            })
        })
    });
    if !has_legacy_token {
        return Ok(());
    }
    let links: Vec<ShareLink> =
        serde_json::from_slice(&data).map_err(|error| wrap(format!("parse store: {error}")))?;
    let rewritten = serde_json::to_vec_pretty(&links)
        .map_err(|error| wrap(format!("marshal store: {error}")))?;
    let root = cap_std::fs::Dir::open_ambient_dir(vault_root, cap_std::ambient_authority())
        .map_err(|error| format!("open vault root: {error}"))?;
    write_atomic_root(
        &root,
        Path::new(".symdesk/server/shares.json"),
        &rewritten,
        0o600,
    )
    .map_err(|error| wrap(format!("create temp file: {error}")))
}

fn read_shares(root: &cap_std::fs::Dir) -> Result<Vec<ShareLink>, ()> {
    let shares_dir = match root.open_dir(".symdesk/server") {
        Ok(directory) => directory,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(_) => return Err(()),
    };
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW);
    }
    let file = match shares_dir.open_with("shares.json", &options) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(_) => return Err(()),
    };
    let metadata = match file.metadata() {
        Ok(metadata) if metadata.is_file() && metadata.len() <= MAX_SHARE_STORE_BYTES => metadata,
        _ => return Err(()),
    };
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    if file
        .take(MAX_SHARE_STORE_BYTES + 1)
        .read_to_end(&mut bytes)
        .is_err()
        || bytes.len() as u64 > MAX_SHARE_STORE_BYTES
    {
        return Err(());
    }
    serde_json::from_slice::<Vec<ShareLink>>(&bytes).map_err(|_| ())
}

async fn handle_revoke_share(
    State(state): State<Arc<AppState>>,
    AxumPath(id): AxumPath<String>,
    Extension(role): Extension<AuthRole>,
) -> Response {
    let _guard = match state.share_write.lock() {
        Ok(guard) => guard,
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "failed to revoke share"),
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(_) => {
            return json_error(
                StatusCode::NOT_FOUND,
                "share link not found or already revoked",
            );
        }
    };
    let mut links = match read_shares(&root) {
        Ok(links) => links,
        Err(()) => {
            return json_error(
                StatusCode::NOT_FOUND,
                "share link not found or already revoked",
            );
        }
    };
    if !role.is_admin()
        && !links
            .iter()
            .any(|link| Some(link.created_by.as_str()) == role.name() && link.id == id)
    {
        return json_error(
            StatusCode::NOT_FOUND,
            "share link not found or already revoked",
        );
    }
    let Some(link) = links.iter_mut().find(|link| link.id == id && !link.expired) else {
        return json_error(
            StatusCode::NOT_FOUND,
            "share link not found or already revoked",
        );
    };
    link.expired = true;
    link.revoked_at = Some(
        OffsetDateTime::now_utc()
            .format(&Rfc3339)
            .unwrap_or_else(|_| go_zero_time()),
    );
    let data = match serde_json::to_vec_pretty(&links) {
        Ok(data) => data,
        Err(_) => {
            return json_error(
                StatusCode::NOT_FOUND,
                "share link not found or already revoked",
            );
        }
    };
    if write_atomic_root(
        &root,
        Path::new(".symdesk/server/shares.json"),
        &data,
        0o600,
    )
    .is_err()
    {
        return json_error(
            StatusCode::NOT_FOUND,
            "share link not found or already revoked",
        );
    }
    json_response(StatusCode::OK, serde_json::json!({"status":"revoked"}))
}

async fn handle_notebooks(State(state): State<Arc<AppState>>) -> Response {
    let notebooks_dir = state.vault_root.join("notebooks");
    let canonical_dir = match fs::canonicalize(&notebooks_dir) {
        Ok(path) if path.starts_with(&state.vault_root) => path,
        Ok(_) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "notebook directory escapes vault",
            );
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return bytes_response(
                StatusCode::OK,
                vec![
                    (header::CONTENT_TYPE, "application/json".to_owned()),
                    (header::CONTENT_LENGTH, "3".to_owned()),
                ],
                b"[]\n".as_slice(),
            );
        }
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let entries = match fs::read_dir(&canonical_dir) {
        Ok(entries) => entries,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let root_dir = match open_current_root(&state) {
        Ok(root_dir) => root_dir,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let mut notebooks: Vec<Notebook> = Vec::new();
    for entry in entries {
        let Ok(entry) = entry else { continue };
        let path = entry.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("md") {
            continue;
        }
        let Ok(canonical_path) = fs::canonicalize(&path) else {
            continue;
        };
        if !canonical_path.starts_with(&state.vault_root) {
            continue;
        }
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        let relative = format!("notebooks{}{name}", std::path::MAIN_SEPARATOR);
        let Ok(contents) = read_root_file(&root_dir, Path::new(&relative)) else {
            continue;
        };
        if let Ok(notebook) = parse_notebook(&relative, &contents) {
            notebooks.push(notebook);
        }
    }
    notebooks.sort_by_key(|notebook| notebook.title.to_lowercase());
    let mut body = match serde_json::to_vec(&notebooks) {
        Ok(body) => body,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    body.push(b'\n');
    bytes_response(
        StatusCode::OK,
        vec![
            (header::CONTENT_TYPE, "application/json".to_owned()),
            (header::CONTENT_LENGTH, body.len().to_string()),
        ],
        body,
    )
}

async fn handle_jobs(State(state): State<Arc<AppState>>, query: GoQuery) -> Response {
    let paged = query.has("limit") || query.has("offset");
    let query = JobQuery {
        limit: query.get("limit"),
        offset: query.get("offset"),
    };
    let limit = match query.limit.as_deref().filter(|value| !value.is_empty()) {
        Some(value) => match value.parse::<i64>() {
            Ok(value) if value > 0 => value as usize,
            _ => return json_error(StatusCode::BAD_REQUEST, "limit must be a positive integer"),
        },
        None => 100,
    };
    let offset = match query.offset.as_deref().filter(|value| !value.is_empty()) {
        Some(value) => match value.parse::<i64>() {
            Ok(value) if value >= 0 => value as usize,
            _ => {
                return json_error(
                    StatusCode::BAD_REQUEST,
                    "offset must be a non-negative integer",
                );
            }
        },
        None => 0,
    };
    let mut jobs = match read_jobs(&state) {
        Ok(jobs) => jobs,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    jobs.sort_by(|left, right| {
        let left = OffsetDateTime::parse(&left.created_at, &Rfc3339);
        let right = OffsetDateTime::parse(&right.created_at, &Rfc3339);
        match (left, right) {
            (Ok(left), Ok(right)) => right.cmp(&left),
            _ => std::cmp::Ordering::Equal,
        }
    });
    let total = jobs.len();
    let start = offset.min(total);
    if !paged {
        jobs.truncate(limit);
        return json_response(StatusCode::OK, jobs);
    }
    let end = start.saturating_add(limit).min(total);
    json_response(
        StatusCode::OK,
        JobPage {
            jobs: jobs.drain(start..end).collect(),
            total,
            limit,
            offset,
        },
    )
}

async fn handle_worker_input(
    State(state): State<Arc<AppState>>,
    query: GoQuery,
    headers: HeaderMap,
    method: Method,
) -> Response {
    let id = query.get_or_empty("id");
    let id = id.as_str();
    if !valid_job_id(id) {
        return json_error(StatusCode::NOT_FOUND, "job not found");
    }
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "job not found"),
    };
    let job = match read_job_record(&root, id) {
        Ok(job) => job,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "job not found"),
    };
    let relative = match confined_path(&state, &job.source_path) {
        Ok(relative) => relative,
        Err(PathError::Invalid) => {
            return json_error(StatusCode::BAD_REQUEST, "a vault-relative path is required");
        }
    };
    let filename = safe_filename_value(&job.original_name);
    serve_vault_file_as(&state, &relative, &headers, method, "attachment", &filename)
}

async fn handle_worker_fail(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
) -> Response {
    // Go reads limit+1 bytes, so an oversized body is a cut-off document.
    let body = match read_capped_body(
        request.into_body(),
        MAX_WORKER_FAIL_BODY_BYTES.saturating_add(1),
    )
    .await
    {
        Ok(body) => body,
        Err(error) => {
            return json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {error}"));
        }
    };
    let request = match go_json::decode(&go_json::WORKER_FAIL, &body) {
        Ok(decoded) => WorkerFailRequest {
            job_id: decoded.text("job_id"),
            worker_id: decoded.text("worker_id"),
            error: decoded.text("error"),
            retry: decoded.flag("retry"),
        },
        Err(failure) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                &format!("invalid JSON: {}", failure.text()),
            );
        }
    };
    if !valid_job_id(&request.job_id) {
        return json_error(StatusCode::CONFLICT, "invalid job id");
    }
    let _guard = match state.job_retry.lock() {
        Ok(guard) => guard,
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job retry lock failed"),
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(error) => return json_error(StatusCode::CONFLICT, &error.to_string()),
    };
    let mut job = match read_job_record(&root, &request.job_id) {
        Ok(job) => job,
        Err(error) => return json_error(StatusCode::CONFLICT, &error),
    };
    if job.status != "processing" || job.worker_id != request.worker_id {
        return json_error(
            StatusCode::CONFLICT,
            &format!("job is not leased by worker {:?}", request.worker_id),
        );
    }
    job.status = if request.retry { "pending" } else { "failed" }.to_owned();
    job.error = request.error.trim().to_owned();
    job.lease_until = None;
    job.updated_at = OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .unwrap_or_else(|_| go_zero_time());
    if request.retry {
        job.worker_id.clear();
    }
    let directory = match root.open_dir(".symdesk/server/jobs") {
        Ok(directory) => directory,
        Err(error) => return json_error(StatusCode::CONFLICT, &error.to_string()),
    };
    let path = PathBuf::from(format!("{}.json", request.job_id));
    let data = match serde_json::to_vec_pretty(&job) {
        Ok(data) => data,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    if let Err(error) = write_atomic_root(&directory, &path, &data, 0o600) {
        return json_error(StatusCode::CONFLICT, &error.to_string());
    }
    json_response(StatusCode::OK, job)
}

async fn handle_worker_lease(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
) -> Response {
    let body = match read_capped_body(
        request.into_body(),
        MAX_WORKER_LEASE_BODY_BYTES.saturating_add(1),
    )
    .await
    {
        Ok(body) => body,
        _ => {
            return json_error(
                StatusCode::BAD_REQUEST,
                "worker_id and capabilities are required",
            );
        }
    };
    let parse_body = &body[..body
        .len()
        .min(MAX_WORKER_LEASE_BODY_BYTES.saturating_add(1))];
    let request: WorkerLeaseRequest = match decode_first_json_value(parse_body) {
        Ok(request) => request,
        Err(_) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                "worker_id and capabilities are required",
            );
        }
    };
    let worker_id = request.worker_id.unwrap_or_default();
    if worker_id.trim().is_empty() {
        return json_error(
            StatusCode::BAD_REQUEST,
            "worker_id and capabilities are required",
        );
    }
    let capabilities = request.capabilities.unwrap_or_default();
    if !capabilities.iter().any(|capability| capability == "ocr") {
        return bytes_response(StatusCode::NO_CONTENT, Vec::new(), Vec::new());
    }
    let _guard = match state.job_retry.lock() {
        Ok(guard) => guard,
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job retry lock failed"),
    };
    let mut jobs = match read_jobs(&state) {
        Ok(jobs) => jobs,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    jobs.sort_by(|left, right| {
        let left = OffsetDateTime::parse(&left.created_at, &Rfc3339).ok();
        let right = OffsetDateTime::parse(&right.created_at, &Rfc3339).ok();
        left.cmp(&right)
    });
    let now = OffsetDateTime::now_utc();
    let lease_until = (now + time::Duration::minutes(15))
        .format(&Rfc3339)
        .unwrap_or_else(|_| go_zero_time());
    let updated_at = now.format(&Rfc3339).unwrap_or_else(|_| go_zero_time());
    for mut job in jobs {
        if job.status == "processing"
            && job
                .lease_until
                .as_deref()
                .and_then(|value| OffsetDateTime::parse(value, &Rfc3339).ok())
                .is_some_and(|until| until < now)
        {
            job.status = "pending".to_owned();
            job.worker_id.clear();
            job.lease_until = None;
            job.error.clear();
        }
        if job.status != "pending" || job.capability != "ocr" {
            continue;
        }
        if !valid_job_id(&job.id) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, "invalid job id");
        }
        job.status = "processing".to_owned();
        job.worker_id = worker_id;
        job.lease_until = Some(lease_until);
        job.updated_at = updated_at;
        let root = match open_current_root(&state) {
            Ok(root) => root,
            Err(error) => {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
            }
        };
        let directory = match root.open_dir(".symdesk/server/jobs") {
            Ok(directory) => directory,
            Err(error) => {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
            }
        };
        let path = PathBuf::from(format!("{}.json", job.id));
        let data = match serde_json::to_vec_pretty(&job) {
            Ok(data) => data,
            Err(error) => {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
            }
        };
        if let Err(error) = write_atomic_root(&directory, &path, &data, 0o600) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
        }
        return json_response(StatusCode::OK, job);
    }
    bytes_response(StatusCode::NO_CONTENT, Vec::new(), Vec::new())
}

async fn handle_worker_complete(
    State(state): State<Arc<AppState>>,
    request: Request<Body>,
) -> Response {
    let body = match read_capped_body(
        request.into_body(),
        MAX_WORKER_COMPLETE_BODY_BYTES.saturating_add(1),
    )
    .await
    {
        Ok(body) => body,
        Err(error) => {
            return json_error(StatusCode::BAD_REQUEST, &format!("invalid JSON: {error}"));
        }
    };
    let parse_body = &body[..body
        .len()
        .min(MAX_WORKER_COMPLETE_BODY_BYTES.saturating_add(1))];
    let request = match go_json::decode(&go_json::WORKER_COMPLETE, parse_body) {
        Ok(decoded) => WorkerCompleteRequest {
            job_id: decoded.text("job_id"),
            worker_id: decoded.text("worker_id"),
            text: decoded.text("text"),
            engine: decoded.text("engine"),
            model: decoded.text("model"),
        },
        Err(failure) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                &format!("invalid JSON: {}", failure.text()),
            );
        }
    };
    if !valid_job_id(&request.job_id) {
        return json_error(StatusCode::NOT_FOUND, "job not found");
    }
    let _guard = match state.job_retry.lock() {
        Ok(guard) => guard,
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job retry lock failed"),
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "job not found"),
    };
    let mut job = match read_job_record(&root, &request.job_id) {
        Ok(job) => job,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "job not found"),
    };
    if job.status != "processing" || job.worker_id != request.worker_id {
        return json_error(StatusCode::CONFLICT, "job is not leased by this worker");
    }
    let note_path = match write_completed_note(&state, &root, &job, &request) {
        Ok(path) => path,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let now = OffsetDateTime::now_utc();
    job.status = "completed".to_owned();
    job.engine = request.engine;
    job.model = request.model;
    job.note_path = note_path;
    job.lease_until = None;
    job.error.clear();
    job.updated_at = now.format(&Rfc3339).unwrap_or_else(|_| go_zero_time());
    let directory = match root.open_dir(".symdesk/server/jobs") {
        Ok(directory) => directory,
        Err(error) => return json_error(StatusCode::CONFLICT, &error.to_string()),
    };
    let path = PathBuf::from(format!("{}.json", job.id));
    let data = match serde_json::to_vec_pretty(&job) {
        Ok(data) => data,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    if let Err(error) = write_atomic_root(&directory, &path, &data, 0o600) {
        return json_error(StatusCode::CONFLICT, &error.to_string());
    }
    json_response(StatusCode::OK, job)
}

fn write_completed_note(
    state: &AppState,
    root: &cap_std::fs::Dir,
    job: &JobRecord,
    request: &WorkerCompleteRequest,
) -> Result<String, String> {
    let extension = Path::new(&job.original_name)
        .extension()
        .and_then(|extension| extension.to_str())
        .map(|extension| format!(".{extension}"))
        .unwrap_or_default();
    let base = job
        .original_name
        .strip_suffix(&extension)
        .unwrap_or(&job.original_name)
        .chars()
        .map(|character| {
            if character == '/' || character == '\\' || character < '\u{20}' {
                '-'
            } else {
                character
            }
        })
        .collect::<String>();
    let base = base.trim_matches([' ', '.']);
    let base = if base.is_empty() { "Document" } else { base };
    let relative = confined_path(state, &format!("inbox/{base}-{}.md", &job.id[..8]))
        .map_err(|_| "a vault-relative path is required".to_owned())?;
    if let Some(parent) = relative
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
    {
        create_parent_directories(root, parent).map_err(|error| error.to_string())?;
    }
    let created = OffsetDateTime::now_utc()
        .replace_nanosecond(0)
        .unwrap_or_else(|_| OffsetDateTime::now_utc())
        .format(&Rfc3339)
        .map_err(|error| error.to_string())?;
    let frontmatter = format!(
        "archive_path: {}\nconfidence: 0\ncreated: \"{}\"\nocr_engine: {}\nocr_model: {}\nstatus: needs_review\ntitle: {}\n",
        yaml_scalar(&job.source_path),
        created,
        yaml_scalar(&request.engine),
        yaml_scalar(&request.model),
        yaml_scalar(base),
    );
    let source_path = job.source_path.replace('\\', "/");
    let content = format!(
        "---\n{frontmatter}---\n\n![[{source_path}]]\n\n## OCR text\n\n{}\n",
        request.text.trim()
    );
    if let Err(error) = write_atomic_root(root, &relative, content.as_bytes(), 0o644) {
        return Err(error.to_string());
    }
    let file_path = match symdesk_index::vault_document_path(&state.vault_root, &relative) {
        Ok(path) => path,
        Err(error) => return Err(error.to_string()),
    };
    let Some(file_key) = file_path.to_str() else {
        return Err("document path is not valid UTF-8".to_owned());
    };
    let document = parse_bytes(file_key, content.as_bytes()).map_err(|error| error.to_string())?;
    let indexed =
        IndexedDocument::from_vault(&document, None).map_err(|error| error.to_string())?;
    let sidecar_path = state
        .vault_root
        .join(".symdesk")
        .join("server")
        .join("sidecar.db");
    let mut sidecar = Sidecar::open(&sidecar_path).map_err(|error| error.to_string())?;
    sidecar
        .index_document(&indexed)
        .map_err(|error| error.to_string())?;
    Ok(relative
        .components()
        .collect::<PathBuf>()
        .to_string_lossy()
        .into_owned())
}

fn yaml_scalar(value: &str) -> String {
    if value.is_empty() {
        return "\"\"".to_owned();
    }
    if value.contains('\n')
        && !value
            .chars()
            .any(|character| character.is_control() && character != '\n')
    {
        let trailing_newlines = value
            .chars()
            .rev()
            .take_while(|character| *character == '\n')
            .count();
        let body = value.trim_end_matches('\n');
        let chomping = match trailing_newlines {
            0 => "-",
            1 => "",
            _ => "+",
        };
        let mut scalar = format!("|{chomping}\n");
        for line in body.split('\n') {
            scalar.push_str("    ");
            scalar.push_str(line);
            scalar.push('\n');
        }
        return scalar;
    }
    if yaml_single_quoted(value) {
        return format!("'{}'", value.replace('\'', "''"));
    }
    if value.chars().any(char::is_control) || yaml_resolves_to_non_string(value) {
        return serde_json::to_string(value).unwrap_or_else(|_| "\"\"".to_owned());
    }
    value.to_owned()
}

fn yaml_single_quoted(value: &str) -> bool {
    value.trim() != value
        || value == "-"
        || value == "..."
        || value == "---"
        || value.starts_with('#')
        || value.contains(": ")
        || value.contains(" #")
}

fn yaml_resolves_to_non_string(value: &str) -> bool {
    let lowercase = value.to_ascii_lowercase();
    if matches!(
        lowercase.as_str(),
        "null" | "~" | "true" | "false" | "yes" | "no" | "on" | "off"
    ) || matches!(lowercase.as_str(), ".inf" | "+.inf" | "-.inf" | ".nan")
    {
        return true;
    }
    if value.parse::<i64>().is_ok() || value.parse::<f64>().is_ok() {
        return true;
    }
    let bytes = value.as_bytes();
    bytes.len() >= 10
        && bytes[0..4].iter().all(u8::is_ascii_digit)
        && bytes[4] == b'-'
        && bytes[5..7].iter().all(u8::is_ascii_digit)
        && bytes[7] == b'-'
        && bytes[8..10].iter().all(u8::is_ascii_digit)
}

fn decode_first_json_value<T>(bytes: &[u8]) -> Result<T, serde_json::Error>
where
    T: for<'de> Deserialize<'de>,
{
    let mut deserializer = serde_json::Deserializer::from_slice(bytes);
    T::deserialize(&mut deserializer)
}

fn deserialize_null_string<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

async fn read_capped_body(body: Body, limit: usize) -> Result<Vec<u8>, String> {
    let mut stream = Box::pin(body.into_data_stream());
    let mut bytes = Vec::with_capacity(limit.min(8 << 10));
    while bytes.len() < limit {
        let next = poll_fn(|context| stream.as_mut().poll_next(context)).await;
        match next {
            Some(Ok(chunk)) => {
                let remaining = limit - bytes.len();
                bytes.extend_from_slice(&chunk[..chunk.len().min(remaining)]);
            }
            Some(Err(error)) => return Err(error.to_string()),
            None => break,
        }
    }
    Ok(bytes)
}

async fn handle_ingest(
    State(state): State<Arc<AppState>>,
    uri: Uri,
    headers: HeaderMap,
    body: Result<Bytes, axum::extract::rejection::BytesRejection>,
) -> Response {
    // Go: MaxBytesReader(100 MiB + 1 MiB) then ParseMultipartForm; every parse or
    // size failure is the same 413.
    let invalid = || {
        json_error(
            StatusCode::PAYLOAD_TOO_LARGE,
            "upload exceeds 100 MiB or is invalid",
        )
    };
    let Ok(body) = body else {
        return invalid();
    };
    let content_type = headers
        .get(header::CONTENT_TYPE)
        .map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned())
        .unwrap_or_default();
    let upload = match symdesk_ingest::gform::read_upload(
        &content_type,
        uri.query().unwrap_or(""),
        &body,
        MAX_UPLOAD_BYTES as i64,
    ) {
        Err(_) => return invalid(),
        Ok(None) => {
            return json_error(
                StatusCode::BAD_REQUEST,
                "multipart field 'file' is required",
            );
        }
        Ok(Some(upload)) => upload,
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let name = safe_upload_filename(&upload.file_name);
    let content_type = upload.content_type;
    let archive_id = match new_job_id() {
        Ok(id) => id,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let now = OffsetDateTime::now_utc();
    let relative = PathBuf::from(format!(
        "archive/{:04}/{:02}/{archive_id}-{name}",
        now.year(),
        u8::from(now.month())
    ));
    if confined_path(&state, relative.to_str().unwrap_or_default()).is_err() {
        return json_error(StatusCode::BAD_REQUEST, "invalid upload path");
    }
    let parent = relative.parent().expect("archive path has a parent");
    if let Err(error) = create_parent_directories(&root, parent) {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    // Go names the temporary file after 12 random bytes (24 hex digits).
    let temporary = parent.join(format!(".upload-{}.tmp", &archive_id[..24]));
    let mut options = cap_std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.mode(0o640);
    }
    let mut file = match root.open_with(&temporary, &options) {
        Ok(file) => file,
        Err(error) => {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
        }
    };
    // Go copies at most MAX_UPLOAD_BYTES + 1 bytes and then rejects an oversized file.
    if upload.data.len() as u64 > MAX_UPLOAD_BYTES {
        drop(file);
        let _ = root.remove_file(&temporary);
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, "upload exceeds 100 MiB");
    }
    if let Err(error) = file.write_all(&upload.data).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = root.remove_file(&temporary);
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    drop(file);
    if let Err(error) = root.rename(&temporary, &root, &relative) {
        let _ = root.remove_file(&temporary);
        // Go's os.Root.Rename error: "renameat <old> <new>: <errno text>".
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!(
                "renameat {} {}: {}",
                temporary.display(),
                relative.display(),
                go_errno_text(&error)
            ),
        );
    }
    let id = match new_job_id() {
        Ok(id) => id,
        Err(error) => {
            let _ = root.remove_file(&relative);
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
    };
    let job_dir = Path::new(".symdesk/server/jobs");
    let mut builder = cap_std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use cap_std::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    if let Err(error) = root.create_dir_with(job_dir, &builder) {
        let _ = root.remove_file(&relative);
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    let timestamp = format_rfc3339(SystemTime::now());
    let job = JobRecord {
        id: id.clone(),
        schema_version: 1,
        status: "pending".to_owned(),
        source_path: relative.to_string_lossy().replace('\\', "/"),
        original_name: name,
        content_type,
        capability: "ocr".to_owned(),
        worker_id: String::new(),
        engine: String::new(),
        model: String::new(),
        note_path: String::new(),
        error: String::new(),
        created_at: timestamp.clone(),
        updated_at: timestamp,
        lease_until: None,
    };
    let job_path = job_dir.join(format!("{id}.json"));
    let data = match serde_json::to_vec_pretty(&job) {
        Ok(data) => data,
        Err(error) => {
            let _ = root.remove_file(&relative);
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
        }
    };
    if let Err(error) = write_atomic_root(&root, &job_path, &data, 0o600) {
        let _ = root.remove_file(&relative);
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    json_response(StatusCode::ACCEPTED, job)
}

/// Go's `syscall.Errno` text: the C library message without Rust's " (os error N)"
/// suffix and with a lowercase first letter.
fn go_errno_text(error: &std::io::Error) -> String {
    let text = error.to_string();
    let text = text.split(" (os error").next().unwrap_or(&text);
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_lowercase().chain(chars).collect(),
        None => String::new(),
    }
}

fn new_job_id() -> Result<String, String> {
    let mut bytes = [0_u8; 16];
    getrandom::fill(&mut bytes).map_err(|error| format!("create job id: {error}"))?;
    let mut id = String::with_capacity(32);
    for byte in bytes {
        let _ = write!(id, "{byte:02x}");
    }
    Ok(id)
}

/// `filepath.Base` on a slash-separated path: "" is ".", trailing slashes are
/// dropped and an all-slash path is "/".
fn go_path_base(path: &str) -> &str {
    if path.is_empty() {
        return ".";
    }
    let path = path.trim_end_matches('/');
    if path.is_empty() {
        return "/";
    }
    path.rsplit('/').next().unwrap_or(path)
}

fn safe_upload_filename(name: &str) -> String {
    let name = name.replace('\\', "/");
    let name = go_path_base(&name).trim();
    if name.is_empty() || name == "." {
        "document.bin".to_owned()
    } else {
        name.to_owned()
    }
}

async fn handle_retry_job(State(state): State<Arc<AppState>>, query: GoQuery) -> Response {
    let _guard = match state.job_retry.lock() {
        Ok(guard) => guard,
        Err(_) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job retry lock failed"),
    };
    let query = JobRetryQuery {
        id: query.get("id"),
    };
    let Some(id) = query.id.as_deref().filter(|id| valid_job_id(id)) else {
        return json_error(StatusCode::CONFLICT, "invalid job id");
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let jobs = match root.open_dir(".symdesk/server/jobs") {
        Ok(jobs) => jobs,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return json_error(StatusCode::CONFLICT, "job not found");
        }
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let relative = PathBuf::from(format!("{id}.json"));
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let file = match jobs.open_with(&relative, &options) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            // Go: os.OpenInRoot's *PathError text, returned verbatim by Retry.
            return json_error(
                StatusCode::CONFLICT,
                &format!("openat {id}.json: no such file or directory"),
            );
        }
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let metadata = match file.metadata() {
        Ok(metadata) if metadata.is_file() && metadata.len() <= 1 << 20 => metadata,
        Ok(metadata) if metadata.len() > 1 << 20 => {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job file exceeds 1 MiB");
        }
        Ok(_) => {
            return json_error(
                StatusCode::INTERNAL_SERVER_ERROR,
                "job file is not a regular file",
            );
        }
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    if let Err(error) = file.take((1 << 20) + 1).read_to_end(&mut bytes) {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    if bytes.len() > 1 << 20 {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, "job file exceeds 1 MiB");
    }
    let mut job: JobRecord = match serde_json::from_slice(&bytes) {
        Ok(job) => job,
        Err(error) => {
            return json_error(StatusCode::CONFLICT, &format!("decode job {id}: {error}"));
        }
    };
    if OffsetDateTime::parse(&job.created_at, &Rfc3339).is_err()
        || OffsetDateTime::parse(&job.updated_at, &Rfc3339).is_err()
        || job
            .lease_until
            .as_deref()
            .is_some_and(|value| OffsetDateTime::parse(value, &Rfc3339).is_err())
    {
        return json_error(StatusCode::CONFLICT, "invalid job timestamp");
    }
    if job.status != "failed" {
        return json_error(StatusCode::CONFLICT, "only failed jobs can be retried");
    }
    job.status = "pending".to_owned();
    job.worker_id.clear();
    job.lease_until = None;
    job.error.clear();
    job.updated_at = OffsetDateTime::now_utc()
        .format(&Rfc3339)
        .unwrap_or_else(|_| go_zero_time());
    let data = match serde_json::to_vec_pretty(&job) {
        Ok(data) => data,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    if let Err(error) = write_atomic_root(&jobs, &relative, &data, 0o600) {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    json_response(StatusCode::OK, job)
}

fn valid_job_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|byte| byte.is_ascii_hexdigit())
}

fn read_job_record(root: &cap_std::fs::Dir, id: &str) -> Result<JobRecord, String> {
    let directory = root
        .open_dir(".symdesk/server/jobs")
        .map_err(|error| error.to_string())?;
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let name = format!("{id}.json");
    let file = directory
        .open_with(&name, &options)
        .map_err(|error| error.to_string())?;
    let metadata = file.metadata().map_err(|error| error.to_string())?;
    if !metadata.is_file() {
        return Err("job file is not a regular file".to_owned());
    }
    if metadata.len() > 1 << 20 {
        return Err("job file exceeds 1 MiB".to_owned());
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    file.take((1 << 20) + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| error.to_string())?;
    if bytes.len() > 1 << 20 {
        return Err("job file exceeds 1 MiB".to_owned());
    }
    serde_json::from_slice(&bytes).map_err(|error| error.to_string())
}

fn read_jobs(state: &AppState) -> Result<Vec<JobRecord>, String> {
    let root = open_current_root(state).map_err(|error| error.to_string())?;
    let directory = match root.open_dir(".symdesk/server/jobs") {
        Ok(directory) => directory,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(format!("read job store: {error}")),
    };
    let entries = directory
        .read_dir(".")
        .map_err(|error| format!("read job store: {error}"))?;
    let mut names = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|error| format!("read job store: {error}"))?;
        if entry
            .file_type()
            .map_err(|error| error.to_string())?
            .is_dir()
        {
            continue;
        }
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if !name.ends_with(".json") {
            continue;
        }
        let id = &name[..name.len() - ".json".len()];
        if id.len() != 32 || !id.bytes().all(|byte| byte.is_ascii_hexdigit()) {
            return Err("invalid job id".to_owned());
        }
        names.push(name.to_owned());
    }
    // Go's os.ReadDir sorts names. Keep that order when creation timestamps tie.
    names.sort();
    let mut jobs = Vec::with_capacity(names.len());
    for name in names {
        let mut options = cap_std::fs::OpenOptions::new();
        options.read(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.custom_flags(libc::O_NONBLOCK);
        }
        let file = directory
            .open_with(&name, &options)
            .map_err(|error| format!("{error}"))?;
        let metadata = file.metadata().map_err(|error| error.to_string())?;
        if !metadata.is_file() {
            return Err("job file is not a regular file".to_owned());
        }
        if metadata.len() > 1 << 20 {
            return Err("job file exceeds 1 MiB".to_owned());
        }
        let mut bytes = Vec::with_capacity(metadata.len() as usize);
        file.take((1 << 20) + 1)
            .read_to_end(&mut bytes)
            .map_err(|error| error.to_string())?;
        if bytes.len() > 1 << 20 {
            return Err("job file exceeds 1 MiB".to_owned());
        }
        let job: JobRecord = serde_json::from_slice(&bytes)
            .map_err(|error| format!("decode job {}: {error}", &name[..name.len() - 5]))?;
        OffsetDateTime::parse(&job.created_at, &Rfc3339)
            .map_err(|error| format!("decode job created_at: {error}"))?;
        OffsetDateTime::parse(&job.updated_at, &Rfc3339)
            .map_err(|error| format!("decode job updated_at: {error}"))?;
        if let Some(lease_until) = job.lease_until.as_deref() {
            OffsetDateTime::parse(lease_until, &Rfc3339)
                .map_err(|error| format!("decode job lease_until: {error}"))?;
        }
        jobs.push(job);
    }
    Ok(jobs)
}

fn go_zero_time() -> String {
    "0001-01-01T00:00:00Z".to_owned()
}

#[derive(Serialize)]
struct NotebookResponse {
    id: String,
    path: String,
    title: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    description: String,
    created: String,
    sources: Vec<NotebookSource>,
}

#[derive(Serialize)]
struct NotebookSource {
    path: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    title: String,
    #[serde(skip_serializing_if = "is_false")]
    missing: bool,
}

fn is_false(value: &bool) -> bool {
    !value
}

async fn handle_notebook(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    let reference = id.trim();
    if reference.is_empty() {
        return json_error(StatusCode::BAD_REQUEST, "notebook id is required");
    }

    let root_dir = match open_current_root(&state) {
        Ok(root_dir) => root_dir,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "notebook not found"),
    };
    // Go: svc.NotebookGet(id) -> notebook.Resolve; every failure is wrapped as
    // "notebook not found: <err>" (path, read and "is not a notebook note").
    let notebook = match symdesk_vault::load_notebook(&state.vault_root, reference) {
        Ok(notebook) => notebook,
        Err(error) => {
            return json_error(
                StatusCode::NOT_FOUND,
                &format!("notebook not found: {error}"),
            );
        }
    };

    let source_paths = notebook.sources.clone();
    let allowed = if role.is_admin() {
        None
    } else {
        role.name()
            .map(|name| acl_can_read_many(&state, name, &source_paths))
    };
    let sources = notebook
        .sources
        .iter()
        .filter(|path| {
            allowed
                .as_ref()
                .is_none_or(|allowed| allowed.contains(*path))
        })
        .map(|path| {
            let source = secure_path(&state.vault_root, path).ok().and_then(|_| {
                read_root_file(&root_dir, Path::new(path))
                    .ok()
                    .and_then(|bytes| parse_bytes(path, &bytes).ok())
            });
            let missing = source.is_none();
            NotebookSource {
                path: path.clone(),
                title: source.map_or_else(String::new, |document| document.title),
                missing,
            }
        })
        .collect();

    let mut body = match serde_json::to_vec(&NotebookResponse {
        id: notebook.id,
        path: notebook.path,
        title: notebook.title,
        description: notebook.description,
        created: notebook.created,
        sources,
    }) {
        Ok(body) => body,
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string()),
    };
    body.push(b'\n');
    bytes_response(
        StatusCode::OK,
        vec![
            (header::CONTENT_TYPE, "application/json".to_owned()),
            (header::CONTENT_LENGTH, body.len().to_string()),
        ],
        body,
    )
}

async fn handle_snapshot(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    headers: HeaderMap,
    method: Method,
) -> Response {
    let payload = match state.snapshot_cache.get_or_build(
        || current_root_identity(&state),
        || snapshot_payload(&state),
    ) {
        Ok(value) => value,
        Err(error) if error == SNAPSHOT_TOO_LARGE => {
            return json_error(StatusCode::PAYLOAD_TOO_LARGE, SNAPSHOT_TOO_LARGE);
        }
        Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
    };
    let filtered_payload = if role.is_admin() {
        None
    } else if let Some(username) = role.name() {
        match filtered_snapshot_payload(&state, &payload, username) {
            Ok(payload) => Some(payload),
            Err(error) => return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error),
        }
    } else {
        None
    };
    let payload = filtered_payload.as_ref().unwrap_or(payload.as_ref());
    let SnapshotPayload {
        plain,
        compressed,
        etag,
    } = payload;
    let quoted = format!("\"{etag}\"");
    let mut common = vec![(header::ETAG, quoted.clone())];
    if headers
        .get(header::IF_NONE_MATCH)
        .and_then(|value| value.to_str().ok())
        == Some(quoted.as_str())
    {
        return bytes_response(StatusCode::NOT_MODIFIED, common, Vec::new());
    }
    common.push((header::CONTENT_TYPE, "application/json".to_owned()));
    let gzip = headers
        .get(header::ACCEPT_ENCODING)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.contains("gzip"));
    if gzip {
        common.push((header::CONTENT_ENCODING, "gzip".to_owned()));
        common.push((header::CONTENT_LENGTH, compressed.len().to_string()));
        return bytes_response(
            StatusCode::OK,
            common,
            if method == Method::HEAD {
                axum::body::Bytes::new()
            } else {
                compressed.clone()
            },
        );
    }
    common.push((header::CONTENT_LENGTH, plain.len().to_string()));
    if method == Method::HEAD {
        return bytes_response(StatusCode::OK, common, Vec::new());
    }
    bytes_response(StatusCode::OK, common, plain.clone())
}

fn filtered_snapshot_payload(
    state: &AppState,
    payload: &SnapshotPayload,
    username: &str,
) -> Result<SnapshotPayload, String> {
    let mut snapshot: Snapshot = serde_json::from_slice(&payload.plain)
        .map_err(|error| format!("invalid cached snapshot: {error}"))?;
    let paths = snapshot
        .notes
        .iter()
        .map(|note| note.path.clone())
        .collect::<Vec<_>>();
    let allowed = acl_can_read_many(state, username, &paths);
    snapshot.notes.retain(|note| allowed.contains(&note.path));
    let mut plain = serde_json::to_vec(&WorkerSnapshot {
        notes: snapshot.notes,
        generated_at: snapshot.generated_at,
    })
    .map_err(|error| error.to_string())?;
    plain.push(b'\n');
    if plain.len() as u64 > MAX_SNAPSHOT_BYTES {
        return Err(SNAPSHOT_TOO_LARGE.to_owned());
    }
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(&plain)
        .map_err(|error| error.to_string())?;
    let compressed = encoder.finish().map_err(|error| error.to_string())?;
    if compressed.len() as u64 > MAX_SNAPSHOT_BYTES {
        return Err(SNAPSHOT_TOO_LARGE.to_owned());
    }
    Ok(SnapshotPayload {
        plain: plain.into(),
        compressed: compressed.into(),
        etag: format!("{}:{username}", payload.etag),
    })
}

async fn handle_file(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    query: GoQuery,
    headers: HeaderMap,
    method: Method,
) -> Response {
    let query = FileQuery {
        path: query.get("path"),
    };
    let requested = query.path.as_deref().unwrap_or_default();
    if requested == ".symdesk" || requested.starts_with(".symdesk/") {
        return json_error(
            StatusCode::BAD_REQUEST,
            "internal server files are not available through the document API",
        );
    }
    let relative = match confined_path(&state, requested) {
        Ok(path) => path,
        Err(PathError::Invalid) => {
            return json_error(StatusCode::BAD_REQUEST, "a vault-relative path is required");
        }
    };
    if !role.is_admin()
        && role.name().is_some_and(|username| {
            !acl_can_access(&state, username, &normalize_snapshot_path(&relative), false)
        })
    {
        return json_error(StatusCode::FORBIDDEN, "access denied");
    }
    serve_vault_file(&state, &relative, &headers, method)
}

fn serve_vault_file(
    state: &AppState,
    relative: &Path,
    headers: &HeaderMap,
    method: Method,
) -> Response {
    let filename = safe_filename(relative);
    serve_vault_file_as(state, relative, headers, method, "inline", &filename)
}

fn serve_vault_file_as(
    state: &AppState,
    relative: &Path,
    headers: &HeaderMap,
    method: Method,
    disposition: &str,
    filename: &str,
) -> Response {
    let root_dir = match open_current_root(state) {
        Ok(root_dir) => root_dir,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "file not found"),
    };
    let mut file = match root_dir.open(relative) {
        Ok(file) => file,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "file not found"),
    };
    let metadata = match file.metadata() {
        Ok(metadata) if metadata.is_file() => metadata,
        _ => return json_error(StatusCode::NOT_FOUND, "file not found"),
    };
    let length = metadata.len();
    let modified = metadata
        .modified()
        .map(|value| value.into_std())
        .unwrap_or(UNIX_EPOCH);
    let zero_time = modified == UNIX_EPOCH;
    let last_modified = fmt_http_date(modified);
    let disposition = format!("{disposition}; filename={filename:?}");
    // Go `http.ServeContent`: Last-Modified, then RFC 7232 preconditions (the
    // vault files carry no ETag), then the content type and ranges.
    let mut early = vec![(header::CONTENT_DISPOSITION, disposition.clone())];
    if !zero_time {
        early.push((header::LAST_MODIFIED, last_modified.clone()));
    }
    let range_header = match check_preconditions(headers, &method, modified, zero_time) {
        Preconditions::Failed => {
            return bytes_response(StatusCode::PRECONDITION_FAILED, early, Vec::new());
        }
        Preconditions::NotModified => {
            return bytes_response(StatusCode::NOT_MODIFIED, early, Vec::new());
        }
        Preconditions::Proceed(range) => range,
    };
    let sample = match read_sample(&mut file, length) {
        Ok(sample) => sample,
        Err(_) => return json_error(StatusCode::NOT_FOUND, "file not found"),
    };
    let content_type = content_type(relative, &sample);
    let mut common = vec![
        (header::CONTENT_TYPE, content_type.clone()),
        (header::CONTENT_DISPOSITION, disposition),
    ];
    if !zero_time {
        common.push((header::LAST_MODIFIED, last_modified));
    }
    let mut ranges = match parse_range(&range_header, length) {
        Ok(ranges) => ranges,
        Err(RangeError::NoOverlap) if length == 0 => Vec::new(),
        Err(RangeError::NoOverlap) => {
            return range_error_response(
                relative,
                "invalid range: failed to overlap",
                Some(format!("bytes */{length}")),
            );
        }
        Err(RangeError::Invalid) => {
            return range_error_response(relative, "invalid range", None);
        }
    };
    if ranges.iter().map(|(_, size)| *size).sum::<u64>() > length {
        ranges.clear();
    }
    let mut status = StatusCode::OK;
    let mut send_size = length;
    let mut segments = vec![Segment::File(0, length)];
    match ranges.len() {
        0 => {}
        1 => {
            let (start, size) = ranges[0];
            send_size = size;
            status = StatusCode::PARTIAL_CONTENT;
            segments = vec![Segment::File(start, size)];
            common.push((header::CONTENT_RANGE, range_label(start, size, length)));
        }
        _ => {
            status = StatusCode::PARTIAL_CONTENT;
            let mut boundary = [0_u8; 30];
            if getrandom::fill(&mut boundary).is_err() {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, "multipart boundary");
            }
            let boundary = hex_lower(&boundary);
            segments = Vec::new();
            for (index, (start, size)) in ranges.iter().enumerate() {
                let lead = if index == 0 { "" } else { "\r\n" };
                segments.push(Segment::Text(format!(
                    "{lead}--{boundary}\r\nContent-Range: {}\r\nContent-Type: {content_type}\r\n\r\n",
                    range_label(*start, *size, length)
                )));
                segments.push(Segment::File(*start, *size));
            }
            segments.push(Segment::Text(format!("\r\n--{boundary}--\r\n")));
            send_size = segments
                .iter()
                .map(|segment| match segment {
                    Segment::Text(text) => text.len() as u64,
                    Segment::File(_, size) => *size,
                })
                .sum();
            common.retain(|(name, _)| *name != header::CONTENT_TYPE);
            common.push((
                header::CONTENT_TYPE,
                format!("multipart/byteranges; boundary={boundary}"),
            ));
        }
    }
    common.push((header::ACCEPT_RANGES, "bytes".to_owned()));
    common.push((header::CONTENT_LENGTH, send_size.to_string()));
    if method == Method::HEAD {
        return bytes_response(status, common, Vec::new());
    }
    if send_size > MAX_NOTE_BYTES {
        return bytes_response(status, common, stream_segments(file, segments));
    }
    let mut body = Vec::with_capacity(send_size as usize);
    for segment in segments {
        match segment {
            Segment::Text(text) => body.extend_from_slice(text.as_bytes()),
            Segment::File(start, size) => match read_at(&mut file, start, size) {
                Ok(part) => body.extend_from_slice(&part),
                Err(_) => return json_error(StatusCode::NOT_FOUND, "file not found"),
            },
        }
    }
    bytes_response(status, common, body)
}

/// One piece of a (possibly multipart) file response.
enum Segment {
    Text(String),
    File(u64, u64),
}

/// Go `httpRange.contentRange` (an empty range prints `bytes 0--1/0`).
fn range_label(start: u64, size: u64, length: u64) -> String {
    format!(
        "bytes {start}-{}/{length}",
        i128::from(start) + i128::from(size) - 1
    )
}

fn hex_lower(bytes: &[u8]) -> String {
    use std::fmt::Write as _;
    bytes.iter().fold(String::new(), |mut out, byte| {
        let _ = write!(out, "{byte:02x}");
        out
    })
}

enum Preconditions {
    Failed,
    NotModified,
    Proceed(String),
}

/// Go `net/http.checkPreconditions` for a resource without an ETag.
fn check_preconditions(
    headers: &HeaderMap,
    method: &Method,
    modified: SystemTime,
    zero_time: bool,
) -> Preconditions {
    fn trim(text: &str) -> &str {
        text.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'))
    }
    fn value(headers: &HeaderMap, name: header::HeaderName) -> &str {
        headers
            .get(name)
            .and_then(|value| value.to_str().ok())
            .unwrap_or_default()
    }
    // `scanETag`: returns the entity tag and the text after it.
    fn scan_etag(text: &str) -> Option<(&str, &str)> {
        let text = trim(text);
        let start = if text.starts_with("W/") { 2 } else { 0 };
        let bytes = text.as_bytes();
        if bytes.len() < start + 2 || bytes[start] != b'"' {
            return None;
        }
        for index in start + 1..bytes.len() {
            match bytes[index] {
                0x21 | 0x23..=0x7e | 0x80..=0xff => {}
                b'"' => return Some((&text[..=index], &text[index + 1..])),
                _ => return None,
            }
        }
        None
    }
    let seconds = |time: SystemTime| {
        time.duration_since(UNIX_EPOCH)
            .map_or(0, |duration| duration.as_secs())
    };
    let get_or_head = method == Method::GET || method == Method::HEAD;
    let parse_time = |text: &str| parse_http_date(text).ok();

    // If-Match: no ETag exists, so only `*` can match.
    let mut if_match = None;
    let header_value = value(headers, header::IF_MATCH);
    if !header_value.is_empty() {
        let mut rest = header_value;
        let mut matched = false;
        loop {
            rest = trim(rest);
            if rest.is_empty() {
                break;
            }
            if let Some(after) = rest.strip_prefix(',') {
                rest = after;
                continue;
            }
            if rest.starts_with('*') {
                matched = true;
                break;
            }
            match scan_etag(rest) {
                Some((_, remain)) => rest = remain,
                None => break,
            }
        }
        if_match = Some(matched);
    }
    let mut failed = if_match == Some(false);
    if if_match.is_none() {
        let header_value = value(headers, header::IF_UNMODIFIED_SINCE);
        if !header_value.is_empty()
            && !zero_time
            && let Some(time) = parse_time(header_value)
        {
            failed = seconds(modified) > seconds(time);
        }
    }
    if failed {
        return Preconditions::Failed;
    }
    // If-None-Match.
    let header_value = value(headers, header::IF_NONE_MATCH);
    if header_value.is_empty() {
        if get_or_head {
            let header_value = value(headers, header::IF_MODIFIED_SINCE);
            if !header_value.is_empty()
                && !zero_time
                && let Some(time) = parse_time(header_value)
                && seconds(modified) <= seconds(time)
            {
                return Preconditions::NotModified;
            }
        }
    } else {
        let mut rest = header_value;
        let mut matches_any = false;
        loop {
            rest = trim(rest);
            if rest.is_empty() {
                break;
            }
            if let Some(after) = rest.strip_prefix(',') {
                rest = after;
                continue;
            }
            if rest.starts_with('*') {
                matches_any = true;
                break;
            }
            match scan_etag(rest) {
                Some((etag, remain)) => {
                    // The weak comparison against the missing ETag.
                    if etag.strip_prefix("W/").unwrap_or(etag).is_empty() {
                        matches_any = true;
                        break;
                    }
                    rest = remain;
                }
                None => break,
            }
        }
        if matches_any {
            return if get_or_head {
                Preconditions::NotModified
            } else {
                Preconditions::Failed
            };
        }
    }
    let mut range = value(headers, header::RANGE).to_owned();
    if !range.is_empty() && get_or_head {
        let if_range = value(headers, header::IF_RANGE);
        if !if_range.is_empty() {
            // An entity tag never matches (there is none); a date must be the
            // modification time to the second.
            let matches_date = scan_etag(if_range).is_none()
                && parse_time(if_range).is_some_and(|time| seconds(time) == seconds(modified));
            if !matches_date {
                range.clear();
            }
        }
    }
    Preconditions::Proceed(range)
}

fn stream_segments(file: cap_std::fs::File, segments: Vec<Segment>) -> Body {
    let (sender, receiver) = tokio::sync::mpsc::channel(2);
    tokio::task::spawn_blocking(move || {
        let mut file = file;
        for segment in segments {
            let (start, mut remaining) = match segment {
                Segment::Text(text) => {
                    if sender.blocking_send(Ok(text.into_bytes())).is_err() {
                        return;
                    }
                    continue;
                }
                Segment::File(start, size) => (start, size),
            };
            if let Err(error) = file.seek(SeekFrom::Start(start)) {
                let _ = sender.blocking_send(Err(error));
                return;
            }
            while remaining > 0 {
                let mut chunk = vec![0; remaining.min(64 * 1024) as usize];
                match file.read(&mut chunk) {
                    Ok(0) => {
                        let _ = sender
                            .blocking_send(Err(io::Error::from(io::ErrorKind::UnexpectedEof)));
                        return;
                    }
                    Ok(read) => {
                        remaining -= read as u64;
                        chunk.truncate(read);
                        if sender.blocking_send(Ok(chunk)).is_err() {
                            return;
                        }
                    }
                    Err(error) => {
                        let _ = sender.blocking_send(Err(error));
                        return;
                    }
                }
            }
        }
    });
    Body::from_stream(BodyReceiver(receiver))
}

async fn handle_put_file(
    State(state): State<Arc<AppState>>,
    Extension(role): Extension<AuthRole>,
    query: GoQuery,
    body: Body,
) -> Response {
    let query = FileQuery {
        path: query.get("path"),
    };
    let requested = query.path.as_deref().unwrap_or_default();
    let relative = match confined_path(&state, requested) {
        Ok(path) if extension_is_markdown(&path) => path,
        _ => {
            return json_error(
                StatusCode::BAD_REQUEST,
                "only vault-relative Markdown files can be updated",
            );
        }
    };
    if !role.is_admin()
        && role.name().is_some_and(|username| {
            !acl_can_access(&state, username, &normalize_snapshot_path(&relative), true)
        })
    {
        return json_error(StatusCode::FORBIDDEN, "access denied");
    }
    let data = match to_bytes(body, MAX_NOTE_BYTES as usize + 1).await {
        Ok(data) if data.len() as u64 <= MAX_NOTE_BYTES => data,
        Ok(_) => {
            return json_error(StatusCode::PAYLOAD_TOO_LARGE, "request body exceeds limit");
        }
        Err(error) => return json_error(StatusCode::PAYLOAD_TOO_LARGE, &error.to_string()),
    };
    let root = match open_current_root(&state) {
        Ok(root) => root,
        Err(error) => {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error);
        }
    };
    if let Some(parent) = relative
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        && let Err(error) = create_parent_directories(&root, parent)
    {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    if let Err(error) = write_atomic_root(&root, &relative, &data, 0o644) {
        return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
    }
    let file_path = match symdesk_index::vault_document_path(&state.vault_root, &relative) {
        Ok(path) => path,
        Err(error) => {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
        }
    };
    let Some(file_key) = file_path.to_str() else {
        return json_error(
            StatusCode::INTERNAL_SERVER_ERROR,
            "document path is not valid UTF-8",
        );
    };
    if let Ok(document) = parse_bytes(file_key, &data) {
        let indexed = match IndexedDocument::from_vault(&document, None) {
            Ok(indexed) => indexed,
            Err(error) => {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
            }
        };
        let sidecar_path = state
            .vault_root
            .join(".symdesk")
            .join("server")
            .join("sidecar.db");
        let mut sidecar = match Sidecar::open(&sidecar_path) {
            Ok(sidecar) => sidecar,
            Err(error) => {
                return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
            }
        };
        if let Err(error) = sidecar.index_document(&indexed) {
            return json_error(StatusCode::INTERNAL_SERVER_ERROR, &error.to_string());
        }
    }
    json_response(StatusCode::OK, json!({"status": "updated"}))
}

fn extension_is_markdown(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return false;
    };
    name.rsplit_once('.')
        .is_some_and(|(_, extension)| extension.eq_ignore_ascii_case("md"))
}

fn create_parent_directories(root: &cap_std::fs::Dir, path: &Path) -> io::Result<()> {
    // Go `os.Root.MkdirAll` reports an existing last component that is a
    // symlink leaving the root as `mkdirat X: statat X: path escapes from parent`.
    if root
        .symlink_metadata(path)
        .is_ok_and(|metadata| metadata.is_symlink())
        && let Err(error) = root.metadata(path)
        && error.kind() == io::ErrorKind::PermissionDenied
    {
        let name = path.to_string_lossy();
        return Err(io::Error::other(format!(
            "mkdirat {name}: statat {name}: path escapes from parent"
        )));
    }
    let mut builder = cap_std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    {
        use cap_std::fs::DirBuilderExt;
        builder.mode(0o750);
    }
    root.create_dir_with(path, &builder)
}

fn write_atomic_root(
    root: &cap_std::fs::Dir,
    path: &Path,
    data: &[u8],
    mode: u32,
) -> io::Result<()> {
    #[cfg(not(unix))]
    let _ = mode;
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty());
    for _ in 0..100 {
        let counter = PUT_TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let name = format!(".symdesk-http-put-{}-{counter}.tmp", std::process::id());
        let temporary = parent.map_or_else(|| PathBuf::from(&name), |parent| parent.join(&name));
        let mut options = cap_std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use cap_std::fs::OpenOptionsExt;
            options.mode(mode);
        }
        let mut file = match root.open_with(&temporary, &options) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        };
        let result = (|| {
            file.write_all(data)?;
            file.sync_all()?;
            drop(file);
            root.rename(&temporary, root, path)
        })();
        if result.is_err() {
            let _ = root.remove_file(&temporary);
        }
        return result;
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "create temporary file: too many collisions",
    ))
}

fn range_error_response(path: &Path, message: &str, content_range: Option<String>) -> Response {
    let body = format!("{message}\n").into_bytes();
    let mut headers = vec![
        (
            header::CONTENT_DISPOSITION,
            format!("inline; filename=\"{}\"", safe_filename(path)),
        ),
        (header::CONTENT_TYPE, "text/plain; charset=utf-8".to_owned()),
        (header::CONTENT_LENGTH, body.len().to_string()),
    ];
    if let Some(content_range) = content_range {
        headers.push((header::CONTENT_RANGE, content_range));
    }
    bytes_response(StatusCode::RANGE_NOT_SATISFIABLE, headers, body)
}

fn read_sample(file: &mut cap_std::fs::File, length: u64) -> io::Result<Vec<u8>> {
    file.seek(SeekFrom::Start(0))?;
    let sample_len = length.min(512) as usize;
    let mut sample = vec![0; sample_len];
    file.read_exact(&mut sample)?;
    Ok(sample)
}

fn read_at(file: &mut cap_std::fs::File, start: u64, length: u64) -> io::Result<Vec<u8>> {
    file.seek(SeekFrom::Start(start))?;
    let length = usize::try_from(length)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "file is too large"))?;
    let mut body = vec![0; length];
    file.read_exact(&mut body)?;
    Ok(body)
}

struct BodyReceiver<T>(tokio::sync::mpsc::Receiver<T>);

impl<T> futures_core::Stream for BodyReceiver<T> {
    type Item = T;

    fn poll_next(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<T>> {
        self.get_mut().0.poll_recv(context)
    }
}

async fn handle_not_found() -> Response {
    bytes_response(
        StatusCode::NOT_FOUND,
        vec![(header::CONTENT_TYPE, "text/plain; charset=utf-8".to_owned())],
        b"404 page not found\n".to_vec(),
    )
}

fn open_current_root(state: &AppState) -> Result<cap_std::fs::Dir, String> {
    cap_std::fs::Dir::open_ambient_dir(&state.vault_root, cap_std::ambient_authority())
        .map_err(|error| format!("open vault root: {error}"))
}

fn read_root_file(root: &cap_std::fs::Dir, relative: &Path) -> io::Result<Vec<u8>> {
    let mut options = cap_std::fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use cap_std::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NONBLOCK);
    }
    let file = root.open_with(relative, &options)?;
    let metadata = file.metadata()?;
    if !metadata.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "vault path is not a regular file",
        ));
    }
    if metadata.len() > MAX_NOTEBOOK_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "vault file exceeds 64 MiB read limit",
        ));
    }
    let mut contents = Vec::with_capacity(metadata.len() as usize);
    file.take(MAX_NOTEBOOK_FILE_BYTES + 1)
        .read_to_end(&mut contents)?;
    if contents.len() as u64 > MAX_NOTEBOOK_FILE_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "vault file exceeds 64 MiB read limit",
        ));
    }
    Ok(contents)
}

fn current_root_identity(state: &AppState) -> Option<RootIdentity> {
    #[cfg(unix)]
    {
        let root = open_current_root(state).ok()?;
        let metadata = root.dir_metadata().ok()?;
        use cap_std::fs::MetadataExt;
        Some(RootIdentity::Stable(format!(
            "{}:{}",
            metadata.dev(),
            metadata.ino()
        )))
    }
    #[cfg(not(unix))]
    {
        let root = open_current_root(state).ok()?;
        let metadata = root.dir_metadata().ok()?;
        Some(RootIdentity::Stable(format!("{metadata:?}")))
    }
}

fn normalize_snapshot_path(path: &Path) -> String {
    path.to_str().unwrap_or_default().to_owned()
}

fn read_snapshot_bytes<R: Read>(reader: R, bytes: &mut Vec<u8>) -> io::Result<usize> {
    reader.take(MAX_NOTE_BYTES + 1).read_to_end(bytes)
}

#[cfg(test)]
#[derive(Default)]
struct InjectedReadFailure {
    emitted: bool,
}

#[cfg(test)]
impl Read for InjectedReadFailure {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.emitted {
            return Err(io::Error::other("injected snapshot read failure"));
        }
        if buffer.is_empty() {
            return Ok(0);
        }
        self.emitted = true;
        let count = buffer.len().min(3);
        buffer[..count].copy_from_slice(&b"par"[..count]);
        Ok(count)
    }
}

fn snapshot_payload(state: &AppState) -> Result<SnapshotPayload, String> {
    let mut files = Vec::new();
    let mut etag_material = String::new();
    let mut aggregate_note_bytes = 0_u64;
    let root_dir = open_current_root(state)?;
    walk_markdown_with(&state.vault_root, |relative| {
        // Preserve the pre-cache adapter's explicit rejection rather than
        // silently aliasing invalid paths to empty or replacement strings.
        if relative.to_str().is_none() {
            return Err(io::Error::other("vault path is not UTF-8"));
        }
        let logical_path = normalize_snapshot_path(relative);
        let mut file = match root_dir.open(relative) {
            Ok(file) => file,
            // An external symlink, a concurrently removed file, and a file
            // replaced by an escaping symlink are all intentionally omitted.
            // The opened capability is the security boundary; no path is read
            // again after this point.
            Err(_) => return Ok(()),
        };
        let metadata = match file.metadata() {
            Ok(metadata) if metadata.is_file() && metadata.len() <= MAX_NOTE_BYTES => metadata,
            _ => return Ok(()),
        };
        // Reserve for JSON keys, timestamps, path/ETag material, and separators
        // before allocating the note content. The serialized snapshot is
        // checked again below for exact plain and gzip bounds.
        let note_overhead = SNAPSHOT_NOTE_OVERHEAD_BYTES
            .checked_add(logical_path.len() as u64)
            .ok_or_else(|| io::Error::other(SNAPSHOT_TOO_LARGE))?;
        aggregate_note_bytes = aggregate_note_bytes
            .checked_add(metadata.len())
            .and_then(|size| size.checked_add(note_overhead))
            .ok_or_else(|| io::Error::other(SNAPSHOT_TOO_LARGE))?;
        if aggregate_note_bytes > MAX_SNAPSHOT_BYTES {
            return Err(io::Error::other(SNAPSHOT_TOO_LARGE));
        }
        let mut bytes =
            Vec::with_capacity((metadata.len() as usize).min(MAX_NOTE_BYTES as usize + 1));
        #[cfg(test)]
        let injected_failure = state.snapshot_cache.take_read_failure();
        #[cfg(test)]
        let read_result = if injected_failure {
            read_snapshot_bytes(InjectedReadFailure::default(), &mut bytes)
        } else {
            read_snapshot_bytes(&mut file, &mut bytes)
        };
        #[cfg(not(test))]
        let read_result = read_snapshot_bytes(&mut file, &mut bytes);
        read_result?;
        if bytes.len() as u64 > MAX_NOTE_BYTES {
            return Ok(());
        }
        let modified = metadata
            .modified()
            .map(|value| value.into_std())
            .unwrap_or(UNIX_EPOCH);
        let mtime_ns = unix_nanos(modified);
        let _ = writeln!(etag_material, "{logical_path}\0{}\0{mtime_ns}", bytes.len());
        files.push(SnapshotNote {
            path: logical_path,
            content: String::from_utf8_lossy(&bytes).into_owned(),
            modified_at: format_rfc3339(modified),
        });
        Ok(())
    })
    .map_err(|error| error.to_string())?;
    let etag = symdesk_vault::sha256_hex(etag_material.as_bytes());
    let snapshot = Snapshot {
        generated_at: format_rfc3339(SystemTime::now()),
        notes: files,
    };
    let mut plain = serde_json::to_vec(&snapshot).map_err(|error| error.to_string())?;
    plain.push(b'\n');
    if plain.len() as u64 > MAX_SNAPSHOT_BYTES {
        return Err(SNAPSHOT_TOO_LARGE.to_owned());
    }
    let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
    std::io::Write::write_all(&mut encoder, &plain).map_err(|error| error.to_string())?;
    let compressed = encoder.finish().map_err(|error| error.to_string())?;
    if compressed.len() as u64 > MAX_SNAPSHOT_BYTES {
        return Err(SNAPSHOT_TOO_LARGE.to_owned());
    }
    Ok(SnapshotPayload {
        plain: plain.into(),
        compressed: compressed.into(),
        etag,
    })
}

fn confined_path(_state: &AppState, requested: &str) -> Result<PathBuf, PathError> {
    if requested.is_empty()
        || requested.contains('\0')
        || requested.contains('\\')
        || Path::new(requested).is_absolute()
        || (requested != "."
            && requested
                .split('/')
                .any(|component| component.is_empty() || component == "." || component == ".."))
    {
        return Err(PathError::Invalid);
    }
    let relative = Path::new(requested);
    if relative.components().any(|component| {
        matches!(
            component,
            Component::ParentDir | Component::RootDir | Component::Prefix(_)
        )
    }) {
        return Err(PathError::Invalid);
    }
    if relative
        .components()
        .next()
        .is_some_and(|component| component.as_os_str() == ".symdesk")
    {
        return Err(PathError::Invalid);
    }
    Ok(relative.to_path_buf())
}

/// Go `net/http.parseRange`: `(start, length)` pairs, empty when the header is
/// absent, empty or lists more than 200 ranges.
fn parse_range(value: &str, size: u64) -> Result<Vec<(u64, u64)>, RangeError> {
    const MAX_RANGES: usize = 200;
    fn trim(text: &str) -> &str {
        text.trim_matches(|c| matches!(c, ' ' | '\t' | '\r' | '\n'))
    }
    // strconv.ParseInt(text, 10, 64) as a non-negative number.
    fn parse_int(text: &str) -> Option<i64> {
        text.parse::<i64>().ok()
    }
    if value.is_empty() {
        return Ok(Vec::new());
    }
    let list = value.strip_prefix("bytes=").ok_or(RangeError::Invalid)?;
    if list.matches(',').count() + 1 > MAX_RANGES {
        return Ok(Vec::new());
    }
    let size_signed = i64::try_from(size).unwrap_or(i64::MAX);
    let mut ranges = Vec::new();
    let mut no_overlap = false;
    for item in list.split(',') {
        let item = trim(item);
        if item.is_empty() {
            continue;
        }
        let (start, end) = item.split_once('-').ok_or(RangeError::Invalid)?;
        let (start, end) = (trim(start), trim(end));
        if start.is_empty() {
            if end.is_empty() || end.starts_with('-') {
                return Err(RangeError::Invalid);
            }
            let suffix = parse_int(end)
                .filter(|value| *value >= 0)
                .ok_or(RangeError::Invalid)?
                .min(size_signed);
            let begin = size_signed - suffix;
            ranges.push((begin as u64, (size_signed - begin) as u64));
        } else {
            let begin = parse_int(start)
                .filter(|value| *value >= 0)
                .ok_or(RangeError::Invalid)?;
            if begin >= size_signed {
                no_overlap = true;
                continue;
            }
            let length = if end.is_empty() {
                size_signed - begin
            } else {
                let last = parse_int(end)
                    .filter(|value| begin <= *value)
                    .ok_or(RangeError::Invalid)?;
                last.min(size_signed - 1) - begin + 1
            };
            ranges.push((begin as u64, length as u64));
        }
    }
    if no_overlap && ranges.is_empty() {
        return Err(RangeError::NoOverlap);
    }
    Ok(ranges)
}

fn content_type(path: &Path, sample: &[u8]) -> String {
    #[cfg(unix)]
    {
        content_type_with_mime_loader(path, sample, mime::type_by_extension)
    }
    #[cfg(not(unix))]
    {
        content_type_with_mime_loader(path, sample, |_| None)
    }
}

fn content_type_with_mime_loader(
    path: &Path,
    sample: &[u8],
    mime_loader: impl Fn(&str) -> Option<String>,
) -> String {
    let extension = path
        .extension()
        .and_then(|ext| ext.to_str())
        .unwrap_or_default();
    if let Some(system_type) =
        mime_loader(&format!(".{extension}")).filter(|system_type| !system_type.is_empty())
    {
        return system_type;
    }
    match extension.to_ascii_lowercase().as_str() {
        "md" => "text/plain; charset=utf-8".to_owned(),
        "txt" => "text/plain; charset=utf-8".to_owned(),
        "json" => "application/json".to_owned(),
        "html" | "htm" => "text/html; charset=utf-8".to_owned(),
        "css" => "text/css; charset=utf-8".to_owned(),
        "js" => "text/javascript; charset=utf-8".to_owned(),
        "xml" => "application/xml".to_owned(),
        "pdf" => "application/pdf".to_owned(),
        "png" => "image/png".to_owned(),
        "jpg" | "jpeg" => "image/jpeg".to_owned(),
        "gif" => "image/gif".to_owned(),
        "svg" => "image/svg+xml".to_owned(),
        _ => detect_content_type(sample),
    }
}

fn detect_content_type(sample: &[u8]) -> String {
    if sample.starts_with(&[0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a]) {
        return "image/png".to_owned();
    }
    if sample.starts_with(&[0xff, 0xd8, 0xff]) {
        return "image/jpeg".to_owned();
    }
    if sample.starts_with(b"GIF87a") || sample.starts_with(b"GIF89a") {
        return "image/gif".to_owned();
    }
    if sample.starts_with(b"%PDF-") {
        return "application/pdf".to_owned();
    }
    if sample.iter().all(|byte| {
        *byte == b'\t' || *byte == b'\n' || *byte == b'\r' || (0x20..=0x7e).contains(byte)
    }) {
        return "text/plain; charset=utf-8".to_owned();
    }
    "application/octet-stream".to_owned()
}

fn safe_filename(path: &Path) -> String {
    let value = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or_default();
    safe_filename_value(value)
}

fn safe_filename_value(value: &str) -> String {
    let value = value.replace('\\', "/");
    let value = value.rsplit('/').next().unwrap_or_default().trim();
    if value.is_empty() || value == "." {
        "document.bin".to_owned()
    } else {
        value.to_owned()
    }
}

fn format_rfc3339(value: SystemTime) -> String {
    let nanos = unix_nanos(value);
    OffsetDateTime::from_unix_timestamp_nanos(i128::from(nanos))
        .ok()
        .and_then(|value| value.format(&Rfc3339).ok())
        .unwrap_or_else(|| "1970-01-01T00:00:00Z".to_owned())
}

fn unix_nanos(value: SystemTime) -> i64 {
    match value.duration_since(UNIX_EPOCH) {
        Ok(duration) => i64::try_from(duration.as_nanos()).unwrap_or(i64::MAX),
        Err(error) => -i64::try_from(error.duration().as_nanos()).unwrap_or(i64::MAX),
    }
}

fn constant_time_equal(left: &[u8], right: &[u8]) -> bool {
    let mut difference = left.len() ^ right.len();
    for index in 0..left.len().max(right.len()) {
        difference |= usize::from(left.get(index).copied().unwrap_or_default())
            ^ usize::from(right.get(index).copied().unwrap_or_default());
    }
    difference == 0
}

fn json_response(status: StatusCode, value: impl Serialize) -> Response {
    let mut body = serde_json::to_vec(&value)
        .unwrap_or_else(|_| b"{\"error\":\"serialization failed\"}".to_vec());
    body.push(b'\n');
    bytes_response(
        status,
        vec![
            (header::CONTENT_TYPE, "application/json".to_owned()),
            (header::CONTENT_LENGTH, body.len().to_string()),
        ],
        body,
    )
}

fn json_error(status: StatusCode, message: &str) -> Response {
    json_response(status, json!({"error": message}))
}

fn bytes_response(
    status: StatusCode,
    headers: Vec<(header::HeaderName, String)>,
    body: impl Into<Body>,
) -> Response {
    let mut response = Response::new(body.into());
    *response.status_mut() = status;
    for (name, value) in headers {
        if let Ok(value) = HeaderValue::try_from(value) {
            response.headers_mut().insert(name, value);
        }
    }
    response
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        let mut terminate =
            match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                Ok(signal) => signal,
                Err(_) => {
                    let _ = tokio::signal::ctrl_c().await;
                    return;
                }
            };
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {},
            _ = terminate.recv() => {},
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use super::*;

    struct PendingBody;

    impl Stream for PendingBody {
        type Item = Result<Bytes, io::Error>;

        fn poll_next(self: Pin<&mut Self>, _context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
            Poll::Pending
        }
    }

    #[test]
    fn configured_ollama_endpoint_is_restricted_to_loopback_http() {
        for (input, expected) in [
            (
                "http://127.0.0.1:11434/v1",
                Some("http://127.0.0.1:11434/api/generate"),
            ),
            (
                "http://[::1]:11434",
                Some("http://[::1]:11434/api/generate"),
            ),
            ("http://localhost:11434", None),
            ("https://127.0.0.1:11434", None),
            ("http://192.0.2.10:11434", None),
            ("http://user:secret@127.0.0.1:11434", None),
        ] {
            let got = local_ollama_endpoint(input).map(|uri| uri.to_string());
            assert_eq!(got.as_deref(), expected, "endpoint {input}");
        }
    }

    #[test]
    fn ask_paths_use_vault_reference_spelling_for_scope_and_citations() {
        let relative = Path::new("nested").join("Note.md");
        assert_eq!(
            vault_relative_paths(&relative),
            Some(("nested/Note.md".to_owned(), "nested/Note.md".to_owned()))
        );
        assert_eq!(
            vault_relative_paths(Path::new("nested/../outside.md")),
            None
        );
    }

    #[test]
    fn ask_citation_warnings_match_go_source_context_and_deduplicate_paths() {
        let answer = "A normal [[ordinary.md]] link.\n## Sources\n- [[Outside.md#part|outside]]\n- [[outside.txt]]\n## Notes\n- [[not-a-source.md]]\n";
        let warnings = check_citation_warnings(answer, &["inside.md".to_owned()]);
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].path, "Outside.md");
        assert_eq!(warnings[0].line, Some(3));

        let table = "| Name | Source |\n| --- | --- |\n| Report | [[folder/inside.md]] |\n";
        assert!(check_citation_warnings(table, &["FOLDER/inside.txt".to_owned()]).is_empty());

        let frontmatter = "---\nsources:\n  - [[outside.md]]\ntitle: note\n---\nBody\n";
        let warnings = check_citation_warnings(frontmatter, &[]);
        assert_eq!(warnings.len(), 1);
        assert_eq!(warnings[0].line, Some(3));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn command_stream_is_line_buffered_and_emits_terminal_failure_event() {
        let mut child = TokioCommand::new("sh")
            .args([
                "-c",
                "printf 'first\\npartial'; printf 'failure' >&2; exit 7",
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let stderr = child.stderr.take().unwrap();
        let stderr_task = tokio::spawn(read_command_pipe(stderr, MAX_COMMAND_STDERR_BYTES));
        let (sender, mut receiver) = mpsc::channel(1);
        let relay = relay_command_ndjson(stdout, &sender, &mut child, 128);
        tokio::pin!(relay);
        let mut events = Vec::new();
        let status = loop {
            tokio::select! {
                result = &mut relay => break result,
                event = receiver.recv() => events.push(event.unwrap().unwrap()),
            }
        };
        while let Ok(event) = receiver.try_recv() {
            events.push(event.unwrap());
        }

        assert_eq!(events[0], Bytes::from_static(b"first\n"));
        assert_eq!(events[1], Bytes::from_static(b"partial"));
        let status = status.unwrap().unwrap();
        assert_eq!(status.code(), Some(7));
        send_command_error(&sender, "failure").await.unwrap();
        let event: serde_json::Value =
            serde_json::from_slice(&receiver.recv().await.unwrap().unwrap()).unwrap();
        assert_eq!(event["type"], "error");
        assert_eq!(event["message"], "failure");
        let stderr = stderr_task.await.unwrap().unwrap().0;
        assert_eq!(stderr, b"failure");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn command_stream_bounds_lines_and_kills_child_when_client_disconnects() {
        let mut child = TokioCommand::new("sh")
            .args(["-c", "printf '123456\\n'; exec sleep 30"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (sender, mut receiver) = mpsc::channel(1);
        let relay = relay_command_ndjson(stdout, &sender, &mut child, 5);
        let (result, event) = tokio::join!(relay, receiver.recv());

        assert!(result.unwrap().is_none());
        let event: serde_json::Value = serde_json::from_slice(&event.unwrap().unwrap()).unwrap();
        assert_eq!(event["type"], "error");
        assert_eq!(event["message"], "command output exceeded 32 MiB");

        let mut child = TokioCommand::new("sh")
            .args(["-c", "printf 'ready\\n'; exec sleep 30"])
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (sender, mut receiver) = mpsc::channel(1);
        let relay = relay_command_ndjson(stdout, &sender, &mut child, MAX_COMMAND_OUTPUT_BYTES);
        tokio::pin!(relay);
        let first = tokio::select! {
            event = receiver.recv() => event.unwrap().unwrap(),
            result = &mut relay => panic!("relay ended before emitting first line: {result:?}"),
        };
        assert_eq!(first, Bytes::from_static(b"ready\n"));
        drop(receiver);
        assert!(
            tokio::time::timeout(Duration::from_secs(2), &mut relay)
                .await
                .unwrap()
                .unwrap()
                .is_none()
        );
    }

    #[tokio::test]
    async fn command_capture_truncates_without_growing_past_the_limit() {
        let input = vec![b'x'; 64 << 10];
        let (captured, overflow) = read_command_pipe(&input[..], 8).await.unwrap();
        assert!(overflow);
        assert_eq!(captured, b"xxxxxxxx");
    }

    #[test]
    fn command_environment_scrubs_auth_tokens_and_sets_sidecar() {
        let root = Path::new("/vault/root");
        let env = filtered_subprocess_env(
            [
                (OsString::from("PATH"), OsString::from("/bin")),
                (
                    OsString::from("SYMDESK_SERVER_TOKEN"),
                    OsString::from("server-secret"),
                ),
                (
                    OsString::from("SYMDESK_WORKER_TOKEN"),
                    OsString::from("worker-secret"),
                ),
                // C3: the renamed secrets and an inherited sidecar override.
                (
                    OsString::from("SYMAIRA_SERVER_TOKEN"),
                    OsString::from("new-server-secret"),
                ),
                (
                    OsString::from("SYMAIRA_WORKER_TOKEN"),
                    OsString::from("new-worker-secret"),
                ),
                (
                    OsString::from("SYMAIRA_LLM_API_KEY"),
                    OsString::from("llm-secret"),
                ),
                (
                    OsString::from("SYMAIRA_SIDECAR"),
                    OsString::from("/attacker/sidecar.db"),
                ),
                (
                    OsString::from("SYMDESK_SIDECAR"),
                    OsString::from("/attacker/other-sidecar.db"),
                ),
            ],
            root,
        );
        assert!(
            env.iter()
                .any(|(key, value)| key == "PATH" && value == "/bin")
        );
        for secret in [
            "SYMDESK_SERVER_TOKEN",
            "SYMDESK_WORKER_TOKEN",
            "SYMAIRA_SERVER_TOKEN",
            "SYMAIRA_WORKER_TOKEN",
            "SYMAIRA_LLM_API_KEY",
        ] {
            assert!(
                !env.iter().any(|(key, _)| key == secret),
                "{secret} leaked into the remote child"
            );
        }
        let expected_sidecar = Path::new("/vault/root")
            .join(".symdesk/server/sidecar.db")
            .into_os_string();
        assert_eq!(
            env.iter()
                .filter(|(key, _)| key == "SYMAIRA_SIDECAR")
                .map(|(_, value)| value)
                .collect::<Vec<_>>(),
            vec![&expected_sidecar],
            "the new sidecar name must be forced, not inherited"
        );
        assert_eq!(
            env.iter()
                .filter(|(key, _)| key == "SYMDESK_SIDECAR")
                .map(|(_, value)| value)
                .collect::<Vec<_>>(),
            vec![&expected_sidecar],
            "the legacy sidecar name must also be forced"
        );
    }

    #[test]
    fn worker_acl_defaults_public_but_fails_closed_for_malformed_policy_or_root() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-worker-acl-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(&root).unwrap();
        let state = test_state(&root, "test token");
        assert!(acl_can_access(&state, "worker", "note.md", false));
        assert!(acl_can_access(&state, "worker", "note.md", true));
        assert!(acl_can_read_many(&state, "worker", &["note.md".to_owned()]).contains("note.md"));

        fs::create_dir_all(root.join(".symdesk")).unwrap();
        fs::write(root.join(".symdesk/permissions.json"), b"[{").unwrap();
        assert!(!acl_can_access(&state, "worker", "note.md", false));
        assert!(!acl_can_access(&state, "worker", "note.md", true));
        assert!(acl_can_read_many(&state, "worker", &["note.md".to_owned()]).is_empty());

        let missing_root = root.join("missing");
        let unavailable = test_state(&missing_root, "test token");
        assert!(!acl_can_access(&unavailable, "worker", "note.md", false));
        assert!(!acl_can_access(&unavailable, "worker", "note.md", true));
        assert!(acl_can_read_many(&unavailable, "worker", &["note.md".to_owned()]).is_empty());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn named_user_authentication_matches_stored_sha256_token_hash() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-named-auth-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(root.join(".symdesk")).unwrap();
        let token = "named fixture token";
        let hash = symdesk_vault::sha256_hex(token.as_bytes());
        fs::write(
            root.join(".symdesk/users.json"),
            format!(r#"[{{"name":"alice","token_hash":"{hash}","roles":["user"]}}]"#),
        )
        .unwrap();
        let state = test_state(&root, "admin fixture token");

        assert_eq!(
            authenticate_named_user(&state, token),
            Some(AuthRole::User {
                name: "alice".to_owned(),
                roles: vec!["user".to_owned()],
            })
        );
        assert_eq!(authenticate_named_user(&state, "wrong token"), None);
        assert_eq!(authenticate_named_user(&state, ""), None);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn worker_routes_need_no_role_but_admin_routes_stay_closed_to_named_users() {
        // Go's worker handlers check no role (live differential:
        // worker-*-named-user-allowed), so a named user without `worker` may use them.
        for (method, path) in [
            (Method::POST, "/api/v1/worker/lease"),
            (Method::GET, "/api/v1/worker/input"),
            (Method::POST, "/api/v1/worker/complete"),
            (Method::POST, "/api/v1/worker/fail"),
        ] {
            assert!(named_user_route_allowed(&method, path), "{method} {path}");
        }
        assert!(!named_user_route_allowed(&Method::GET, "/api/v1/jobs"));
        assert!(route_requires_admin(&Method::GET, "/api/v1/jobs"));
        assert!(!named_user_route_allowed(&Method::POST, "/api/v1/command"));
        assert!(!named_user_route_allowed(&Method::POST, "/api/v1/ingest"));
        assert!(!named_user_route_allowed(
            &Method::GET,
            "/api/v1/worker/lease"
        ));
    }

    #[test]
    fn completion_yaml_scalars_match_go_yaml_v3_style_choices() {
        for (value, expected) in [
            ("yes", "\"yes\""),
            ("on", "\"on\""),
            ("2026-01-02", "\"2026-01-02\""),
            ("123", "\"123\""),
            ("a: b", "'a: b'"),
            ("x #y", "'x #y'"),
            (" leading", "' leading'"),
            ("é", "é"),
        ] {
            assert_eq!(yaml_scalar(value), expected, "scalar {value:?}");
        }
    }

    #[test]
    fn worker_token_validation_matches_go_configuration_contract() {
        let admin = "0123456789abcdef0123456789abcdef";
        let worker = "fedcba9876543210fedcba9876543210";
        assert_eq!(validate_tokens(admin, None), Ok(()));
        assert_eq!(
            validate_tokens(admin, Some("short")),
            Err("worker token must contain at least 32 characters".to_owned())
        );
        assert_eq!(
            validate_tokens(admin, Some(admin)),
            Err("worker token must differ from the server token".to_owned())
        );
        assert_eq!(validate_tokens(admin, Some(worker)), Ok(()));
    }

    #[test]
    fn worker_auth_route_policy_matches_admin_boundaries() {
        for (method, path, expected) in [
            (Method::GET, "/api/v1/jobs", true),
            (Method::HEAD, "/api/v1/jobs", true),
            (Method::POST, "/api/v1/jobs/retry", true),
            (Method::POST, "/api/v1/ingest", true),
            (Method::POST, "/api/v1/command", true),
            (Method::GET, "/api/v1/status", false),
            (Method::PUT, "/api/v1/files", false),
            (Method::POST, "/api/v1/worker/lease", false),
        ] {
            assert_eq!(
                route_requires_admin(&method, path),
                expected,
                "{method} {path}"
            );
        }
    }

    #[tokio::test]
    async fn create_share_matches_admin_contract_and_persists_only_token_hash() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-create-share-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(root.join("notes")).unwrap();
        fs::write(root.join("notes/readme.md"), "shareable").unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let request = |body: &[u8], authenticated: bool| {
            let mut builder = Request::builder().method(Method::POST).uri("/api/v1/share");
            if authenticated {
                builder = builder.header(
                    header::AUTHORIZATION,
                    "Bearer a sufficiently long test token",
                );
            }
            builder.body(Body::from(body.to_vec())).unwrap()
        };

        assert_eq!(
            app.clone()
                .oneshot(request(br#"{"path":"notes/readme.md","expiry":1}"#, false))
                .await
                .unwrap()
                .status(),
            StatusCode::UNAUTHORIZED
        );
        for (body, status) in [
            (b"{".as_slice(), StatusCode::BAD_REQUEST),
            (br#"{"expiry":1}"#.as_slice(), StatusCode::BAD_REQUEST),
            (
                br#"{"path":"../secret.md","expiry":1}"#.as_slice(),
                StatusCode::BAD_REQUEST,
            ),
            (
                br#"{"path":".symdesk/server/shares.json","expiry":1}"#.as_slice(),
                StatusCode::BAD_REQUEST,
            ),
            (
                br#"{"path":"datasets/private.md","expiry":0}"#.as_slice(),
                StatusCode::FORBIDDEN,
            ),
            (
                br#"{"path":"notes/readme.md","expiry":0}"#.as_slice(),
                StatusCode::BAD_REQUEST,
            ),
            (
                br#"{"path":"notes/missing.md","expiry":1}"#.as_slice(),
                StatusCode::NOT_FOUND,
            ),
        ] {
            let response = app.clone().oneshot(request(body, true)).await.unwrap();
            assert_eq!(
                response.status(),
                status,
                "body: {}",
                String::from_utf8_lossy(body)
            );
        }

        let response = app
            .oneshot(request(br#"{"path":"notes/readme.md","expiry":1}"#, true))
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::CREATED);
        let response: serde_json::Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap())
                .unwrap();
        let id = response["id"].as_str().unwrap();
        let token = response["token"].as_str().unwrap();
        assert_eq!(id.len(), 24);
        assert_eq!(token.len(), 64);
        assert_eq!(response["path"], "notes/readme.md");
        assert_eq!(response["url"], format!("/s/{token}"));

        let stored = fs::read(root.join(".symdesk/server/shares.json")).unwrap();
        let shares: serde_json::Value = serde_json::from_slice(&stored).unwrap();
        assert_eq!(shares[0]["id"], id);
        assert_eq!(shares[0]["created_by"], "admin");
        assert_eq!(
            shares[0]["token_hash"],
            symdesk_vault::sha256_hex(token.as_bytes())
        );
        assert!(String::from_utf8(stored).unwrap().find(token).is_none());
        #[cfg(unix)]
        assert_eq!(
            std::os::unix::fs::PermissionsExt::mode(
                &fs::metadata(root.join(".symdesk/server/shares.json"))
                    .unwrap()
                    .permissions(),
            ) & 0o777,
            0o600
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn get_shares_requires_admin_token_and_omits_secrets() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-shares-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let server_dir = root.join(".symdesk/server");
        fs::create_dir_all(&server_dir).unwrap();
        fs::write(
            server_dir.join("shares.json"),
            br#"[
                {"id":"old","path":"notes/old.md","created_by":"admin","created_at":"2026-01-01T00:00:00Z","expires_at":"2026-01-02T00:00:00Z","token_hash":"old-hash"},
                {"id":"new","path":"notes/new.md","created_by":"admin","created_at":"2026-01-03T00:00:00Z","expires_at":"2026-01-04T00:00:00Z","token_hash":"secret-hash","token":"secret-token","expired":true,"revoked_at":"2026-01-03T12:00:00Z"}
            ]"#,
        )
        .unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let denied = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/shares")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(denied.status(), StatusCode::UNAUTHORIZED);

        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/shares")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = to_bytes(response.into_body(), 1 << 20).await.unwrap();
        let shares: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(shares[0]["id"], "new");
        assert_eq!(shares[0]["expired"], true);
        assert_eq!(shares[1]["id"], "old");
        assert_eq!(shares[0]["token_hash"], "");
        assert!(shares[0].get("token").is_none());
        assert!(shares[1].get("expired").is_none());

        fs::write(
            server_dir.join("shares.json"),
            vec![b' '; MAX_SHARE_STORE_BYTES as usize + 1],
        )
        .unwrap();
        let too_large = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/shares")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(too_large.status(), StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(
            to_bytes(too_large.into_body(), 1 << 20)
                .await
                .unwrap()
                .as_ref(),
            &br#"{"error":"failed to list shares"}
"#[..]
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn public_share_streams_files_over_the_buffer_limit() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-share-large-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(root.join(".symdesk/server")).unwrap();
        let file = fs::File::create(root.join("large.bin")).unwrap();
        file.set_len(MAX_NOTE_BYTES + 1).unwrap();
        fs::write(
            root.join(".symdesk/server/shares.json"),
            serde_json::to_vec(&[ShareLink {
                id: "large".to_owned(),
                path: "large.bin".to_owned(),
                created_by: "admin".to_owned(),
                created_at: "2026-01-01T00:00:00Z".to_owned(),
                expires_at: "2099-01-01T00:00:00Z".to_owned(),
                token_hash: symdesk_vault::sha256_hex(b"large-share-token"),
                expired: false,
                revoked_at: None,
            }])
            .unwrap(),
        )
        .unwrap();

        let response = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )))
        .oneshot(
            Request::builder()
                .uri("/s/large-share-token")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = to_bytes(response.into_body(), (MAX_NOTE_BYTES + 1) as usize)
            .await
            .unwrap();
        assert_eq!(body.len(), (MAX_NOTE_BYTES + 1) as usize);
        assert!(body.iter().all(|byte| *byte == 0));
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn ingest_requires_auth_and_persists_confined_upload_and_private_job() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-ingest-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let boundary = "symdesk-ingest-test-boundary";
        let body = format!(
            "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"../invoice.pdf\"\r\nContent-Type: application/pdf\r\n\r\npdf bytes\r\n--{boundary}--\r\n"
        );
        let request = |authorized: bool| {
            let mut builder = Request::builder()
                .method(Method::POST)
                .uri("/api/v1/ingest")
                .header(
                    header::CONTENT_TYPE,
                    format!("multipart/form-data; boundary={boundary}"),
                );
            if authorized {
                builder = builder.header(
                    header::AUTHORIZATION,
                    "Bearer a sufficiently long test token",
                );
            }
            builder.body(Body::from(body.clone())).unwrap()
        };
        let denied = app.clone().oneshot(request(false)).await.unwrap();
        assert_eq!(denied.status(), StatusCode::UNAUTHORIZED);
        assert!(!root.join("archive").exists());

        let malformed = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/ingest")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .header(
                        header::CONTENT_TYPE,
                        format!("multipart/form-data; boundary={boundary}"),
                    )
                    .body(Body::from(format!(
                        "--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"bad.pdf\"\r\n\r\nbroken"
                    )))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(malformed.status(), StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(
            to_bytes(malformed.into_body(), 1 << 20)
                .await
                .unwrap()
                .as_ref(),
            &br#"{"error":"upload exceeds 100 MiB or is invalid"}
"#[..]
        );

        let missing_file_boundary = "symdesk-ingest-missing-file";
        let missing_file = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::POST)
                    .uri("/api/v1/ingest")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .header(
                        header::CONTENT_TYPE,
                        format!("multipart/form-data; boundary={missing_file_boundary}"),
                    )
                    .body(Body::from(format!(
                        "--{missing_file_boundary}\r\nContent-Disposition: form-data; name=\"other\"\r\n\r\nvalue\r\n--{missing_file_boundary}--\r\n"
                    )))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(missing_file.status(), StatusCode::BAD_REQUEST);

        let response = app.oneshot(request(true)).await.unwrap();
        assert_eq!(response.status(), StatusCode::ACCEPTED);
        let job: serde_json::Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap())
                .unwrap();
        assert_eq!(job["status"], "pending");
        assert_eq!(job["original_name"], "invoice.pdf");
        assert_eq!(job["content_type"], "application/pdf");
        let source = job["source_path"].as_str().unwrap();
        assert!(source.starts_with("archive/"));
        assert!(source.ends_with("-invoice.pdf"));
        let archive_id = Path::new(source)
            .file_name()
            .unwrap()
            .to_str()
            .unwrap()
            .split_once('-')
            .unwrap()
            .0;
        assert_ne!(archive_id, job["id"].as_str().unwrap());
        assert_eq!(fs::read(root.join(source)).unwrap(), b"pdf bytes");
        let job_path = root
            .join(".symdesk/server/jobs")
            .join(format!("{}.json", job["id"].as_str().unwrap()));
        assert_eq!(
            serde_json::from_slice::<JobRecord>(&fs::read(&job_path).unwrap())
                .unwrap()
                .status,
            "pending"
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(root.join(source))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o640
            );
            assert_eq!(
                fs::metadata(job_path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn get_jobs_requires_auth_and_returns_newest_first_pages() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-jobs-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let jobs = root.join(".symdesk/server/jobs");
        fs::create_dir_all(&jobs).unwrap();
        fs::write(
            jobs.join("00000000000000000000000000000001.json"),
            r#"{"id":"00000000000000000000000000000001","schema_version":1,"status":"pending","source_path":"inbox/one.pdf","original_name":"one.pdf","capability":"ocr","created_at":"2026-01-02T03:04:05Z","updated_at":"2026-01-02T03:04:05Z"}"#,
        )
        .unwrap();
        fs::write(
            jobs.join("00000000000000000000000000000002.json"),
            r#"{"id":"00000000000000000000000000000002","schema_version":1,"status":"completed","source_path":"inbox/two.pdf","original_name":"two.pdf","capability":"ocr","created_at":"2026-01-03T03:04:05Z","updated_at":"2026-01-03T03:04:05Z"}"#,
        )
        .unwrap();
        for index in 3..=101 {
            let id = format!("{index:032x}");
            fs::write(
                jobs.join(format!("{id}.json")),
                format!(
                    "{{\"id\":\"{id}\",\"schema_version\":1,\"status\":\"pending\",\"source_path\":\"old.pdf\",\"original_name\":\"old.pdf\",\"capability\":\"ocr\",\"created_at\":\"2025-01-01T00:00:00Z\",\"updated_at\":\"2025-01-01T00:00:00Z\"}}"
                ),
            )
            .unwrap();
        }
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let unauthorized = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs")
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauthorized.status(), StatusCode::UNAUTHORIZED);
        let unpaged = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unpaged.status(), StatusCode::OK);
        let unpaged_body = to_bytes(unpaged.into_body(), 1 << 20).await.unwrap();
        let unpaged_jobs: serde_json::Value = serde_json::from_slice(&unpaged_body).unwrap();
        assert_eq!(unpaged_jobs.as_array().unwrap().len(), 100);
        assert_eq!(unpaged_jobs[0]["status"], "completed");
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/jobs?limit=1&offset=1")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
        let expected = concat!(
            "{\"jobs\":[{\"id\":\"00000000000000000000000000000001\",\"schema_version\":1,",
            "\"status\":\"pending\",\"source_path\":\"inbox/one.pdf\",",
            "\"original_name\":\"one.pdf\",\"capability\":\"ocr\",",
            "\"created_at\":\"2026-01-02T03:04:05Z\",",
            "\"updated_at\":\"2026-01-02T03:04:05Z\"}],\"total\":101,\"limit\":1,\"offset\":1}\n"
        );
        assert_eq!(
            to_bytes(response.into_body(), 1 << 20).await.unwrap(),
            expected.as_bytes()
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn retry_job_resets_failed_state_and_persists_private_file() {
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-retry-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let jobs = root.join(".symdesk/server/jobs");
        fs::create_dir_all(&jobs).unwrap();
        let id = "00000000000000000000000000000001";
        let path = jobs.join(format!("{id}.json"));
        fs::write(
            &path,
            format!(
                "{{\"id\":\"{id}\",\"schema_version\":1,\"status\":\"failed\",\"source_path\":\"inbox/a.pdf\",\"original_name\":\"a.pdf\",\"capability\":\"ocr\",\"worker_id\":\"worker-1\",\"error\":\"broken\",\"created_at\":\"2026-01-02T03:04:05Z\",\"updated_at\":\"2026-01-02T03:04:05Z\",\"lease_until\":\"2026-01-02T03:05:05Z\"}}"
            ),
        )
        .unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let response = app
            .oneshot(
                Request::builder()
                    .method(Method::POST)
                    .uri(format!("/api/v1/jobs/retry?id={id}"))
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let response_job: serde_json::Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 1 << 20).await.unwrap())
                .unwrap();
        assert_eq!(response_job["status"], "pending");
        assert!(response_job["worker_id"].is_null());
        assert!(response_job["error"].is_null());
        assert!(response_job["lease_until"].is_null());
        assert!(
            OffsetDateTime::parse(response_job["updated_at"].as_str().unwrap(), &Rfc3339).unwrap()
                > OffsetDateTime::parse("2026-01-02T03:04:05Z", &Rfc3339).unwrap()
        );

        let persisted_bytes = fs::read(&path).unwrap();
        assert_ne!(persisted_bytes.last(), Some(&b'\n'));
        let persisted: JobRecord = serde_json::from_slice(&persisted_bytes).unwrap();
        assert_eq!(persisted.status, "pending");
        assert!(persisted.worker_id.is_empty());
        assert!(persisted.error.is_empty());
        assert!(persisted.lease_until.is_none());
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    struct RaceCleanup {
        root: PathBuf,
        outside: PathBuf,
        stop: Arc<std::sync::atomic::AtomicBool>,
        writer: Option<std::thread::JoinHandle<()>>,
    }

    #[cfg(unix)]
    impl Drop for RaceCleanup {
        fn drop(&mut self) {
            self.stop.store(true, std::sync::atomic::Ordering::SeqCst);
            if let Some(writer) = self.writer.take() {
                let _ = writer.join();
            }
            let _ = fs::remove_dir_all(&self.root);
            let _ = fs::remove_file(&self.outside);
        }
    }

    #[test]
    fn injected_reader_obeys_empty_and_small_buffers() {
        let mut reader = InjectedReadFailure::default();
        let mut empty = [];
        assert_eq!(reader.read(&mut empty).unwrap(), 0);
        let mut small = [0; 2];
        assert_eq!(reader.read(&mut small).unwrap(), 2);
        assert_eq!(&small, b"pa");
        assert!(reader.read(&mut [0; 1]).is_err());
    }

    #[tokio::test]
    async fn put_file_requires_auth_and_writes_bounded_markdown_atomically() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-put-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).expect("create test root");
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));

        let unauthorized = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::PUT)
                    .uri("/api/v1/files?path=notes/new.md")
                    .body(Body::from("note"))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(unauthorized.status(), StatusCode::UNAUTHORIZED);

        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method(Method::PUT)
                    .uri("/api/v1/files?path=notes/new.MD")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::from("note putneedleunique"))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            fs::read(root.join("notes/new.MD")).unwrap(),
            b"note putneedleunique"
        );
        let sidecar = Sidecar::open(&root.join(".symdesk/server/sidecar.db"))
            .expect("open self-hosted index");
        let hits = sidecar.search("putneedleunique").expect("search index");
        assert!(
            hits.iter()
                .any(|hit| { hit.path == root.join("notes").join("new.MD").to_string_lossy() })
        );
        drop(sidecar);

        let oversized = app
            .oneshot(
                Request::builder()
                    .method(Method::PUT)
                    .uri("/api/v1/files?path=notes/too-big.md")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::from(vec![b'x'; MAX_NOTE_BYTES as usize + 1]))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(oversized.status(), StatusCode::PAYLOAD_TOO_LARGE);
        assert!(!root.join("notes/too-big.md").exists());
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn put_file_cannot_escape_through_a_parent_symlink() {
        use std::os::unix::fs::symlink;

        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-put-link-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let outside = root.with_extension("outside");
        fs::create_dir(&root).expect("create test root");
        fs::create_dir(&outside).expect("create outside dir");
        fs::write(outside.join("sentinel.md"), b"outside").unwrap();
        symlink(&outside, root.join("linked")).unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let response = app
            .oneshot(
                Request::builder()
                    .method(Method::PUT)
                    .uri("/api/v1/files?path=linked/sentinel.md")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::from("changed"))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(fs::read(outside.join("sentinel.md")).unwrap(), b"outside");
        fs::remove_dir_all(root).unwrap();
        fs::remove_dir_all(outside).unwrap();
    }

    #[tokio::test]
    async fn put_file_keeps_written_file_when_sidecar_indexing_fails() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-put-index-failure-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(root.join(".symdesk")).expect("create internal dir");
        fs::write(root.join(".symdesk/server"), b"blocks sidecar directory")
            .expect("block sidecar dir");
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let response = app
            .oneshot(
                Request::builder()
                    .method(Method::PUT)
                    .uri("/api/v1/files?path=notes/persisted.md")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::from("persisted indexedfailuretoken"))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        assert_eq!(
            fs::read(root.join("notes/persisted.md")).unwrap(),
            b"persisted indexedfailuretoken"
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn get_notebook_resolves_titles_and_marks_unavailable_sources_missing() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-notebook-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(root.join("notebooks")).unwrap();
        fs::create_dir_all(root.join("notes")).unwrap();
        fs::write(
            root.join("notebooks/research.md"),
            "---\ntype: notebook\ntitle: Research\ncreated: 2026-01-02\nnotebook_id: research\nsources: [notes/hello.md, notes/missing.md, ../outside.md]\n---\n",
        )
        .unwrap();
        fs::write(
            root.join("notes/hello.md"),
            "---\ntitle: Hello\ncreated: 2026-01-01\n---\nprivate source content\n",
        )
        .unwrap();
        let outside = root.with_extension("outside.md");
        fs::write(&outside, "outside sentinel").unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/notebooks/research")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = to_bytes(response.into_body(), 1 << 20).await.unwrap();
        let body_text = String::from_utf8_lossy(&body);
        let expected_path = format!("notebooks{}research.md", std::path::MAIN_SEPARATOR);
        let expected_path_json = serde_json::to_string(&expected_path).unwrap();
        assert!(
            body_text.starts_with(&format!(
                r#"{{"id":"research","path":{expected_path_json},"title":"Research","created":"","sources":[{{"path":"../outside.md"#
            )),
            "unexpected notebook JSON order: {body_text}"
        );
        let value: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(value["id"], "research");
        assert_eq!(value["sources"][0]["path"], "../outside.md");
        assert_eq!(value["sources"][0]["missing"], true);
        assert_eq!(value["sources"][1]["title"], "Hello");
        assert!(value["sources"][1].get("missing").is_none());
        assert_eq!(value["sources"][2]["missing"], true);
        assert!(!body_text.contains("private source content"));
        fs::remove_dir_all(&root).unwrap();
        fs::remove_file(outside).unwrap();
    }

    #[tokio::test]
    async fn get_notebook_returns_not_found_for_unknown_id() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-notebook-missing-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).unwrap();
        let app = router(Arc::new(test_state(
            &root,
            "a sufficiently long test token",
        )));
        let response = app
            .oneshot(
                Request::builder()
                    .uri("/api/v1/notebooks/missing")
                    .header(
                        header::AUTHORIZATION,
                        "Bearer a sufficiently long test token",
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(response.status(), StatusCode::NOT_FOUND);
        assert_eq!(
            to_bytes(response.into_body(), 1 << 20).await.unwrap(),
            br#"{"error":"notebook not found: notebook not found"}
"#
            .as_slice()
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn notebook_file_reader_rejects_symlink_escape() {
        use std::os::unix::fs::symlink;

        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-notebook-link-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let outside = root.with_extension("outside");
        fs::create_dir(&root).unwrap();
        fs::write(&outside, b"outside sentinel").unwrap();
        symlink(&outside, root.join("linked.md")).unwrap();
        let root_dir =
            cap_std::fs::Dir::open_ambient_dir(&root, cap_std::ambient_authority()).unwrap();
        assert!(read_root_file(&root_dir, Path::new("linked.md")).is_err());
        assert_eq!(fs::read(&outside).unwrap(), b"outside sentinel");
        fs::remove_dir_all(&root).unwrap();
        fs::remove_file(outside).unwrap();
    }

    #[test]
    fn notebook_file_reader_rejects_files_over_limit_before_reading() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-notebook-large-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).unwrap();
        let file = fs::File::create(root.join("large.md")).unwrap();
        file.set_len(MAX_NOTEBOOK_FILE_BYTES + 1).unwrap();
        drop(file);
        let root_dir =
            cap_std::fs::Dir::open_ambient_dir(&root, cap_std::ambient_authority()).unwrap();
        assert!(read_root_file(&root_dir, Path::new("large.md")).is_err());
        drop(root_dir);
        fs::remove_dir_all(root).unwrap();
    }

    fn test_state(root: &Path, token: &str) -> AppState {
        AppState {
            vault_root: root.to_path_buf(),
            token: Arc::from(token.as_bytes()),
            worker_token: None,
            version: String::new(),
            auth_failures: Mutex::new(AuthThrottle::default()),
            snapshot_cache: SnapshotCache::uncached(),
            job_retry: Mutex::new(()),
            share_write: Mutex::new(()),
        }
    }

    #[test]
    fn snapshot_path_normalization_matches_go_to_slash_without_corrupting_unix_names() {
        // Go's filepath.ToSlash is the identity on Unix: backslashes are
        // ordinary name bytes and nothing is cleaned or dropped.
        for input in [
            "folder\\literal\\name.md",
            "folder\\\\name.md",
            "folder\\.\\..\\name.md",
            "folder/mixed\\name.md",
            "folder//name.md",
            "folder\\",
            "",
        ] {
            assert_eq!(normalize_snapshot_path(Path::new(input)), input, "{input}");
        }
    }

    #[test]
    fn notebook_hit_suppresses_fallback_with_vault_reference_spelling() {
        let relative = Path::new("nested").join("Note.md");
        let (_, citation_path) = vault_relative_paths(&relative).expect("vault source path");
        let matched = std::collections::HashSet::from([citation_path]);
        assert!(notebook_source_was_matched("nested/Note.md", &matched));
        assert!(!notebook_source_was_matched("nested/Other.md", &matched));
    }

    #[test]
    fn notebook_ask_preserves_indexed_score_and_exact_source_scope() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-notebook-score-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(root.join("notebooks")).unwrap();
        fs::write(root.join("Hello.md"), b"---\ntitle: Hello\n---\nBody").unwrap();
        fs::write(root.join("Outside.md"), b"Body outsidefixturetoken").unwrap();
        fs::write(
            root.join("notebooks/research.md"),
            b"---\ntype: notebook\nsources:\n  - Hello.md\n---\n",
        )
        .unwrap();
        fs::write(
            root.join("notebooks/empty.md"),
            b"---\ntype: notebook\nsources: []\n---\n",
        )
        .unwrap();
        let root = root.canonicalize().unwrap();
        let mut sidecar = Sidecar::open(&root.join("sidecar.db")).unwrap();
        sidecar.refresh_index(&root).unwrap();
        assert_eq!(sidecar.search("outsidefixturetoken").unwrap().len(), 1);

        let key = symdesk_index::vault_document_path(&root, Path::new("Hello.md")).unwrap();
        assert_eq!(
            sidecar
                .search_scoped("Body", &[key.to_str().unwrap().to_owned()])
                .unwrap()
                .len(),
            1
        );

        let (hits, scope) =
            search_notebook_ask_sources(&root, "research", "Body", &sidecar).unwrap();
        assert_eq!(scope, vec!["Hello.md".to_owned()]);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].path, "Hello.md");
        assert_eq!(hits[0].score, 1.0);

        let (fallback, _) =
            search_notebook_ask_sources(&root, "research", "outsidefixturetoken", &sidecar)
                .unwrap();
        assert_eq!(fallback.len(), 1);
        assert_eq!(fallback[0].path, "Hello.md");
        assert_eq!(fallback[0].score, 0.0);
        let (hits, scope) = search_notebook_ask_sources(&root, "empty", "Body", &sidecar).unwrap();
        assert!(hits.is_empty() && scope.is_empty());
    }

    #[test]
    fn constant_time_comparison_checks_length_without_shortcut() {
        assert!(constant_time_equal(b"token", b"token"));
        assert!(!constant_time_equal(b"token", b"tokens"));
        assert!(!constant_time_equal(b"token", b"tokEn"));
    }

    #[test]
    fn ranges_are_bounded_and_support_suffixes() {
        assert_eq!(parse_range("bytes=0-2", 5), Ok(vec![(0, 3)]));
        assert_eq!(parse_range("bytes=2-", 5), Ok(vec![(2, 3)]));
        assert_eq!(parse_range("bytes=-2", 5), Ok(vec![(3, 2)]));
        assert_eq!(parse_range("bytes=9-", 5), Err(RangeError::NoOverlap));
        assert_eq!(parse_range("bytes=0-1,2-3", 5), Ok(vec![(0, 2), (2, 2)]));
        assert_eq!(parse_range("bytes=", 5), Ok(Vec::new()));
    }

    #[test]
    fn request_timeouts_match_go_server_read_and_write_envelopes() {
        assert_eq!(READ_TIMEOUT, Duration::from_secs(120));
        assert_eq!(HTTP_HEADER_READ_TIMEOUT, Duration::from_secs(10));
        assert_eq!(HTTP_WRITE_TIMEOUT, Duration::from_secs(5 * 60));
        assert_eq!(HTTP_SHUTDOWN_TIMEOUT, Duration::from_secs(15));
        assert_eq!(
            request_timeout_for(&Method::POST, "/api/v1/ai/ask"),
            Some(HTTP_WRITE_TIMEOUT)
        );
        assert_eq!(
            request_timeout_for(&Method::POST, "/api/v1/ai/transform"),
            Some(HTTP_WRITE_TIMEOUT)
        );
        assert_eq!(
            request_timeout_for(&Method::GET, "/api/v1/ai/ask"),
            Some(READ_TIMEOUT)
        );
        assert_eq!(request_timeout_for(&Method::POST, "/api/v1/command"), None);
    }

    #[tokio::test]
    async fn shutdown_drain_waits_for_completed_connections() {
        let mut active = tokio::task::JoinSet::new();
        active.spawn(async {});

        assert!(drain_active_connections(&mut active, Duration::from_secs(1)).await);
        assert!(active.is_empty());
    }

    #[tokio::test]
    async fn shutdown_drain_aborts_stuck_connections_at_deadline() {
        let mut active = tokio::task::JoinSet::new();
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        active.spawn(async move {
            let _ = started_tx.send(());
            std::future::pending::<()>().await;
        });
        started_rx.await.expect("stuck connection task must start");

        assert!(!drain_active_connections(&mut active, Duration::from_millis(1)).await);
        assert!(active.is_empty());
    }

    #[tokio::test]
    async fn ai_request_body_timeout_returns_bounded_408() {
        let body = Body::from_stream(PendingBody);
        let error = read_ai_request_body_with_timeout(body, 32, Duration::from_millis(1))
            .await
            .expect_err("pending request body must time out");
        assert!(matches!(error, AiBodyReadError::Timeout));
    }

    #[tokio::test]
    async fn ai_response_body_times_out_when_provider_stalls() {
        let body = Body::from_stream(PendingBody);
        let deadline = tokio::time::Instant::now() + Duration::from_millis(1);
        let body = Body::from_stream(ResponseDeadlineStream::new(
            body.into_data_stream(),
            deadline,
        ));
        let result = tokio::time::timeout(Duration::from_millis(100), to_bytes(body, 32))
            .await
            .expect("deadline stream must wake the body reader");
        assert!(result.is_err(), "timed out body must become a body error");
    }

    #[test]
    fn aggregate_snapshot_budget_rejects_before_the_next_note_allocation() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-budget-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).expect("create test root");
        for name in ["a.md", "b.md"] {
            let file = fs::File::create(root.join(name)).expect("create note");
            file.set_len(MAX_NOTE_BYTES).expect("size note");
        }
        let state = AppState {
            vault_root: root.clone(),
            token: Arc::from(Vec::<u8>::new()),
            worker_token: None,
            version: String::new(),
            auth_failures: Mutex::new(AuthThrottle::default()),
            snapshot_cache: SnapshotCache::uncached(),
            job_retry: Mutex::new(()),
            share_write: Mutex::new(()),
        };

        assert!(matches!(
            snapshot_payload(&state),
            Err(error) if error == SNAPSHOT_TOO_LARGE
        ));
        fs::remove_dir_all(root).expect("remove test root");
    }

    #[test]
    fn aggregate_snapshot_budget_streams_many_small_notes() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-many-notes-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).expect("create test root");
        let content = vec![b'x'; 20 * 1024];
        for index in 0..1_024 {
            fs::write(root.join(format!("note-{index:04}.md")), &content).expect("write note");
        }
        let state = AppState {
            vault_root: root.clone(),
            token: Arc::from(Vec::<u8>::new()),
            worker_token: None,
            version: String::new(),
            auth_failures: Mutex::new(AuthThrottle::default()),
            snapshot_cache: SnapshotCache::uncached(),
            job_retry: Mutex::new(()),
            share_write: Mutex::new(()),
        };

        assert!(matches!(
            snapshot_payload(&state),
            Err(error) if error == SNAPSHOT_TOO_LARGE
        ));
        fs::remove_dir_all(root).expect("remove test root");
    }

    #[test]
    fn snapshot_plain_payload_bound_rejects_json_expansion() {
        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-plain-budget-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir(&root).expect("create test root");
        fs::write(root.join("quoted.md"), vec![b'"'; MAX_NOTE_BYTES as usize])
            .expect("write quoted note");
        let state = AppState {
            vault_root: root.clone(),
            token: Arc::from(Vec::<u8>::new()),
            worker_token: None,
            version: String::new(),
            auth_failures: Mutex::new(AuthThrottle::default()),
            snapshot_cache: SnapshotCache::uncached(),
            job_retry: Mutex::new(()),
            share_write: Mutex::new(()),
        };

        assert!(matches!(
            snapshot_payload(&state),
            Err(error) if error == SNAPSHOT_TOO_LARGE
        ));
        fs::remove_dir_all(root).expect("remove test root");
    }

    #[test]
    fn authentication_failures_match_go_threshold_and_block() {
        let mut throttle = AuthThrottle::default();
        for _ in 0..4 {
            assert!(throttle.record("127.0.0.1").is_none());
        }
        assert_eq!(throttle.record("127.0.0.1"), Some(AUTH_BLOCK));
        assert!(throttle.record("127.0.0.1").is_some());
        assert!(throttle.record("127.0.0.2").is_none());
        assert_eq!(retry_after_seconds(Duration::from_millis(1_001)), 2);
        assert_eq!(retry_after_seconds(Duration::from_secs(2)), 2);
    }

    #[test]
    fn share_failures_use_an_independent_bucket() {
        let mut throttle = AuthThrottle::default();
        for _ in 0..AUTH_MAX {
            throttle.record("127.0.0.1");
        }
        assert!(throttle.record_share("127.0.0.1").is_none());
        assert!(throttle.record_share("127.0.0.1").is_none());
        assert_eq!(throttle.record_share("127.0.0.1"), Some(SHARE_BLOCK));
        assert!(throttle.record("127.0.0.1").is_some());
    }

    #[test]
    fn ai_requests_use_a_separate_go_sized_bucket() {
        let mut throttle = AuthThrottle::default();
        for _ in 0..AUTH_MAX {
            throttle.record("127.0.0.1");
        }
        for _ in 0..AI_MAX - 1 {
            assert!(throttle.record_ai("127.0.0.1").is_none());
        }
        assert_eq!(throttle.record_ai("127.0.0.1"), Some(AI_BLOCK));
        assert!(throttle.record_ai("127.0.0.1").is_some());
        assert_eq!(throttle.record_ai("127.0.0.2"), None);
    }

    #[test]
    fn transform_fallback_only_runs_without_a_configured_provider() {
        let default = symdesk_core::config::Config::default();
        assert_eq!(
            ai_transform_fallback_text(&default),
            Some(
                "⚠️ **AI feature not configured.**\n\nSet your Ollama endpoint in Settings → AI.\n"
            )
        );

        let mut ollama = default.clone();
        ollama.ollama_url = "http://127.0.0.1:11434".to_owned();
        assert_eq!(ai_transform_fallback_text(&ollama), None);

        let anthropic_without_key = symdesk_core::config::load(
            None,
            &BTreeMap::from([(
                String::from("SYMDESK_LLM_PROVIDER"),
                String::from("anthropic"),
            )]),
        )
        .expect("load unconfigured Anthropic provider");
        assert_eq!(
            ai_transform_fallback_text(&anthropic_without_key),
            Some(
                "⚠️ **AI feature not configured.**\n\nAnthropic API key could not be resolved (missing secret via symvault or environment variable).\n"
            )
        );

        let anthropic_with_key = symdesk_core::config::load(
            None,
            &BTreeMap::from([
                (
                    String::from("SYMDESK_LLM_PROVIDER"),
                    String::from("anthropic"),
                ),
                (
                    String::from("SYMDESK_LLM_API_KEY"),
                    String::from("test-key"),
                ),
            ]),
        )
        .expect("load configured Anthropic provider");
        assert_eq!(ai_transform_fallback_text(&anthropic_with_key), None);

        let env_overrides_file = symdesk_core::config::load(
            Some("llm_provider = \"anthropic\"\nllm_api_key = \"file-key\"\n"),
            &BTreeMap::from([(String::from("SYMDESK_LLM_PROVIDER"), String::from("ollama"))]),
        )
        .expect("load config with environment override");
        assert_eq!(
            ai_transform_fallback_text(&env_overrides_file),
            Some(
                "⚠️ **AI feature not configured.**\n\nSet your Ollama endpoint in Settings → AI.\n"
            ),
            "environment provider must take precedence over TOML"
        );

        let failed_load = ai_transform_config_or_default(Err("invalid TOML".to_owned()))
            .expect("ordinary config load failures keep the Go default fallback");
        assert_eq!(
            ai_transform_fallback_text(&failed_load),
            ai_transform_fallback_text(&default),
            "Go's service constructor uses DefaultConfig when config.Load fails"
        );
        let invalid_environment = ai_transform_config_or_default(Err(
            "environment variable SYMDESK_VAULT is not valid UTF-8".to_owned(),
        ));
        assert_eq!(
            invalid_environment.expect_err("relevant non-Unicode configuration must not default"),
            "environment variable SYMDESK_VAULT is not valid UTF-8"
        );
    }

    #[test]
    fn ask_fallback_is_limited_to_unconfigured_ollama() {
        let default = symdesk_core::config::Config::default();
        assert!(ai_ask_provider_is_unconfigured(&default));

        let mut ollama = default.clone();
        ollama.ollama_url = "http://127.0.0.1:11434".to_owned();
        assert!(!ai_ask_provider_is_unconfigured(&ollama));

        let mut openai_without_ollama = default.clone();
        openai_without_ollama.llm_provider = "openai".to_owned();
        assert!(ai_ask_provider_is_unconfigured(&openai_without_ollama));

        let mut openai_with_ollama = openai_without_ollama;
        openai_with_ollama.ollama_url = "http://127.0.0.1:11434".to_owned();
        assert!(!ai_ask_provider_is_unconfigured(&openai_with_ollama));

        let anthropic = symdesk_core::config::load(
            None,
            &BTreeMap::from([(
                String::from("SYMDESK_LLM_PROVIDER"),
                String::from("anthropic"),
            )]),
        )
        .expect("load unconfigured Anthropic provider");
        assert!(!ai_ask_provider_is_unconfigured(&anthropic));
    }

    #[test]
    fn ask_ndjson_uses_go_html_safe_json_escaping() {
        let mut events = Vec::new();
        push_ai_ask_event(
            &mut events,
            AiAskEvent {
                event_type: "citation",
                text: None,
                path: Some("<doc&>.md"),
                title: Some("Title >\u{2028}"),
                snippet: None,
                score: None,
                tool_name: None,
                status: None,
                citation_warnings: None,
                read_paths: None,
            },
        )
        .unwrap();
        assert_eq!(
            events[0],
            Bytes::from_static(
                b"{\"type\":\"citation\",\"path\":\"\\u003cdoc\\u0026\\u003e.md\",\"title\":\"Title \\u003e\\u2028\"}\n"
            )
        );
    }

    #[test]
    fn confined_paths_match_fs_valid_path_rules() {
        assert!(confined_path(&dummy_state(), ".").is_ok());
        for invalid in ["a//b", "a/./b", "a/../b", "a/", "/a", ""] {
            assert!(
                confined_path(&dummy_state(), invalid).is_err(),
                "expected invalid path: {invalid:?}"
            );
        }
    }

    fn dummy_state() -> AppState {
        AppState {
            vault_root: PathBuf::new(),
            token: Arc::from(Vec::<u8>::new()),
            worker_token: None,
            version: String::new(),
            auth_failures: Mutex::new(AuthThrottle::default()),
            snapshot_cache: SnapshotCache::uncached(),
            job_retry: Mutex::new(()),
            share_write: Mutex::new(()),
        }
    }

    #[test]
    fn range_parser_rejects_overflow_without_unbounded_allocation() {
        // Go parses with ParseInt(…, 10, 64): anything above i64::MAX is invalid.
        assert!(parse_range("bytes=18446744073709551616-", 5).is_err());
        assert!(parse_range("bytes=-18446744073709551616", 5).is_err());
        assert!(parse_range("bytes=0-18446744073709551615", 5).is_err());
        assert_eq!(
            parse_range("bytes=0-9223372036854775807", 5),
            Ok(vec![(0, 5)])
        );
    }

    #[test]
    fn content_type_preserves_original_extension_for_exact_then_lower_lookup() {
        let result = content_type_with_mime_loader(Path::new("note.MD"), b"plain text", |ext| {
            assert_eq!(ext, ".MD");
            None
        });
        assert_eq!(result, "text/plain; charset=utf-8");
    }

    #[test]
    fn content_type_ignores_empty_mime_loader_result_and_falls_back() {
        assert_eq!(
            content_type_with_mime_loader(Path::new("note.md"), b"plain text", |_| {
                Some(String::new())
            }),
            "text/plain; charset=utf-8"
        );
    }

    #[test]
    fn content_type_uses_injected_mime_loader_before_fallbacks() {
        let calls = std::sync::Mutex::new(Vec::new());
        let result = content_type_with_mime_loader(Path::new("note.md"), b"plain text", |ext| {
            calls.lock().unwrap().push(ext.to_owned());
            Some("text/markdown; charset=utf-8".to_owned())
        });
        assert_eq!(result, "text/markdown; charset=utf-8");
        assert_eq!(&*calls.lock().unwrap(), &[".md"]);
    }

    #[test]
    fn serve_content_mime_fallback_matches_representative_types() {
        assert_eq!(
            content_type(Path::new("data.json"), b"{}"),
            "application/json"
        );
        assert_eq!(
            content_type(Path::new("asset.bin"), &[0, 1, 2]),
            "application/octet-stream"
        );
        assert_eq!(detect_content_type(&[]), "text/plain; charset=utf-8");
    }

    #[cfg(unix)]
    #[test]
    fn opened_root_allows_internal_but_rejects_external_symlinks() {
        use std::os::unix::fs::symlink;

        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-symlink-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let outside = root.with_extension("outside");
        fs::create_dir(&root).expect("create test root");
        fs::write(root.join("inside.md"), b"inside").expect("write inside");
        fs::write(&outside, b"outside").expect("write outside");
        symlink("inside.md", root.join("internal.md")).expect("create internal link");
        symlink(&outside, root.join("external.md")).expect("create external link");

        let dir = cap_std::fs::Dir::open_ambient_dir(&root, cap_std::ambient_authority())
            .expect("open test root");
        let mut internal = dir.open("internal.md").expect("open internal link");
        let mut content = String::new();
        internal
            .read_to_string(&mut content)
            .expect("read internal link");
        assert_eq!(content, "inside");
        assert!(dir.open("external.md").is_err());

        fs::remove_dir_all(&root).expect("remove test root");
        fs::remove_file(outside).expect("remove outside file");
    }

    #[cfg(unix)]
    #[test]
    fn opened_root_rejects_external_symlink_replacement_races() {
        use std::{
            os::unix::fs::symlink,
            sync::{
                Arc,
                atomic::{AtomicBool, Ordering},
            },
            thread,
        };

        let root = std::env::temp_dir().join(format!(
            "symdesk-protocol-race-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        let outside = root.with_extension("outside");
        fs::create_dir(&root).expect("create test root");
        fs::write(root.join("inside.md"), b"inside").expect("write inside");
        fs::write(&outside, b"outside").expect("write outside");
        let raced = root.join("raced.md");
        let replacement = root.join("raced.replacement");
        symlink("inside.md", &raced).expect("create initial internal link");

        let dir = Arc::new(
            cap_std::fs::Dir::open_ambient_dir(&root, cap_std::ambient_authority())
                .expect("open test root"),
        );
        let stop = Arc::new(AtomicBool::new(false));
        let writer_stop = Arc::clone(&stop);
        let writer_root = root.clone();
        let writer = thread::spawn(move || {
            for iteration in 0..20_000 {
                if writer_stop.load(Ordering::SeqCst) {
                    break;
                }
                let target = if iteration % 2 == 0 {
                    "inside.md".to_owned()
                } else {
                    writer_root
                        .with_extension("outside")
                        .to_string_lossy()
                        .into_owned()
                };
                let _ = fs::remove_file(&replacement);
                if symlink(target, &replacement).is_err() {
                    continue;
                }
                if fs::rename(&replacement, &raced).is_err() {
                    let _ = fs::remove_file(&replacement);
                }
            }
        });
        let mut cleanup = RaceCleanup {
            root,
            outside,
            stop,
            writer: Some(writer),
        };

        for _ in 0..20_000 {
            let Ok(mut file) = dir.open("raced.md") else {
                continue;
            };
            let mut bytes = Vec::new();
            match file.read_to_end(&mut bytes) {
                Ok(_) => assert_eq!(bytes, b"inside", "unexpected snapshot bytes"),
                Err(_) => assert!(
                    bytes.is_empty() || b"inside".starts_with(&bytes),
                    "partial read disclosed outside bytes"
                ),
            }
        }
        cleanup.stop.store(true, Ordering::SeqCst);
        cleanup.writer.take().unwrap().join().unwrap();
    }

    /// Go's server keeps a connection with an unread request body half-open
    /// (`closeWriteAndWait`) so a client that is still uploading can read the
    /// early response. Closing a socket with unread data instead makes the
    /// kernel send RST, which discards the already-delivered response on the
    /// client (observed on macOS as `write: broken pipe` in #1202).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn over_limit_command_body_response_survives_continued_upload() {
        assert_early_response_survives_upload(
            "POST /api/v1/command",
            true,
            br#"{"arguments":["not-real"]}"#,
            MAX_COMMAND_DRAIN_BYTES + (64 << 10),
            MAX_COMMAND_BODY_BYTES,
            403,
        )
        .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn auth_rejection_response_survives_continued_upload() {
        assert_early_response_survives_upload("POST /api/v1/command", false, b"", 0, 2 << 20, 401)
            .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn capped_read_response_survives_continued_upload() {
        assert_early_response_survives_upload(
            "POST /api/v1/worker/lease",
            true,
            b"{",
            MAX_WORKER_LEASE_BODY_BYTES + (16 << 10),
            2 << 20,
            400,
        )
        .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn unknown_route_response_survives_continued_upload() {
        assert_early_response_survives_upload("POST /not-a-route", true, b"", 0, 2 << 20, 404)
            .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn method_rejection_response_survives_continued_upload() {
        assert_early_response_survives_upload("POST /healthz", true, b"", 0, 2 << 20, 405).await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn successful_bodyless_handler_response_survives_continued_upload() {
        assert_early_response_survives_upload("GET /healthz", true, b"", 0, 2 << 20, 200).await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn body_read_timeout_response_survives_continued_upload() {
        assert_early_response_survives_upload(
            "POST /test-body-timeout",
            true,
            b"",
            0,
            2 << 20,
            408,
        )
        .await;
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn consumed_bodies_preserve_keep_alive() {
        let app = Router::new().route("/echo", post(|body: Bytes| async move { body }));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(serve(
            listener,
            app,
            async {
                let _ = stop_rx.await;
            },
            None,
        ));
        let client = tokio::task::spawn_blocking(move || {
            use std::io::{BufRead, BufReader, Read, Write};
            let socket = std::net::TcpStream::connect(address).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            let mut socket = BufReader::new(socket);
            // Reuse the very same connection after fixed-length, chunked and
            // empty bodies. None should receive Connection: close or linger.
            for framing in [
                "Content-Length: 3\r\n\r\nabc",
                "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
                "Content-Length: 0\r\n\r\n",
            ] {
                write!(
                    socket.get_mut(),
                    "POST /echo HTTP/1.1\r\nHost: {address}\r\n{framing}"
                )
                .unwrap();
                let mut line = String::new();
                socket.read_line(&mut line).unwrap();
                assert!(line.starts_with("HTTP/1.1 200 "), "{line:?}");
                let mut length = 0;
                loop {
                    line.clear();
                    assert!(socket.read_line(&mut line).unwrap() > 0);
                    if line == "\r\n" {
                        break;
                    }
                    let lower = line.to_ascii_lowercase();
                    assert!(!lower.starts_with("connection: close"));
                    if let Some(value) = lower.strip_prefix("content-length: ") {
                        length = value.trim().parse().unwrap();
                    }
                }
                let mut response = vec![0; length];
                socket.read_exact(&mut response).unwrap();
                assert_eq!(
                    response,
                    if framing.starts_with("Content-Length: 0") {
                        b"".as_slice()
                    } else {
                        b"abc".as_slice()
                    }
                );
            }
        })
        .await;
        let _ = stop_tx.send(());
        server.await.unwrap().unwrap();
        client.unwrap();
    }

    async fn assert_early_response_survives_upload(
        request_line: &'static str,
        authorized: bool,
        prefix: &'static [u8],
        first: usize,
        total: usize,
        expected: u16,
    ) {
        use std::io::{Read as _, Write as _};

        let root = std::env::temp_dir().join(format!(
            "symdesk-over-limit-linger-{}-{}",
            std::process::id(),
            unix_nanos(SystemTime::now())
        ));
        fs::create_dir_all(&root).unwrap();
        let token = "a sufficiently long test token";
        let app = router(Arc::new(test_state(&root, token))).route(
            "/test-body-timeout",
            post(|request: Request<Body>| async move {
                // Exercise the common boundary after cancelling a pending body
                // read, without waiting the production 120-second deadline.
                match tokio::time::timeout(
                    Duration::from_millis(20),
                    read_command_request(request.into_body()),
                )
                .await
                {
                    Err(_) => json_error(StatusCode::REQUEST_TIMEOUT, "request timed out"),
                    Ok(_) => panic!("the test client must leave the body pending"),
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(serve(
            listener,
            app,
            async {
                let _ = stop_rx.await;
            },
            None,
        ));

        let client = tokio::task::spawn_blocking(move || {
            let token = if authorized { token } else { "" };
            let mut socket = std::net::TcpStream::connect(address).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            socket
                .set_write_timeout(Some(Duration::from_secs(10)))
                .unwrap();
            let head = format!(
                "{request_line} HTTP/1.1\r\nHost: {address}\r\nAuthorization: Bearer {token}\r\nContent-Type: application/json\r\nContent-Length: {total}\r\n\r\n"
            );
            // Send only enough to trigger the early response. The declared
            // remainder stays unread until after the response is available.
            let mut body = prefix.to_vec();
            body.resize(first, b'a');
            socket.write_all(head.as_bytes()).unwrap();
            socket.write_all(&body).unwrap();

            // Wait until the response is in our receive buffer, but do not
            // read it yet; then give the server time to close its side.
            let mut probe = [0_u8; 1];
            socket.peek(&mut probe).unwrap();
            std::thread::sleep(Duration::from_millis(150));

            // Keep uploading the rest of the declared body. Go's client
            // surfaces a failed body write (EPIPE/ECONNRESET) as the request
            // error when it races the response, so the upload must succeed.
            let rest = vec![b'a'; total - first];
            let upload = socket.write_all(&rest);

            let mut response = Vec::new();
            let read = socket.read_to_end(&mut response);
            (upload, read.map(|_| ()), response)
        });
        let (upload, read, response) = client.await.unwrap();
        let _ = stop_tx.send(());
        let _ = tokio::time::timeout(Duration::from_secs(20), server).await;
        let _ = fs::remove_dir_all(&root);

        let text = String::from_utf8_lossy(&response).into_owned();
        assert!(
            upload.is_ok(),
            "continued upload failed after the early response: {upload:?}"
        );
        assert!(
            read.is_ok(),
            "reading the response failed: {read:?}; received {text:?}"
        );
        assert!(
            text.starts_with(&format!("HTTP/1.1 {expected} ")),
            "complete early {expected} response expected, got {text:?}"
        );
        assert!(text.to_ascii_lowercase().contains("connection: close\r\n"));
        let (headers, body) = text.split_once("\r\n\r\n").expect("response headers");
        let length: usize = headers
            .lines()
            .find_map(|line| {
                line.to_ascii_lowercase()
                    .strip_prefix("content-length: ")
                    .map(|value| value.parse().unwrap())
            })
            .expect("response content length");
        assert_eq!(body.len(), length, "response body truncated: {text:?}");
    }
}
