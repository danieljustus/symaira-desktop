//! Shared, bounded native memory HTTP owner.
//!
//! The native `memory serve` runtime: every route runs the same native
//! pipelines as the CLI against the one embedded store. There is no hidden Go
//! process and no second store.

use crate::{EmbeddingGenerator, Store, StoreError};
pub use routes::is_memory_route;
use std::sync::Arc;
pub use wire::{Body as ReplyBody, Reply};

mod auth;
mod authority;
mod go_json;
mod log;
mod middleware;
mod port_guard;
mod read;
mod rfc3339;
mod routes;
mod server;
mod stats;
mod sync;
mod sync_decode;
#[cfg(test)]
mod tests;
mod wire;
mod write;

/// Options explicitly owned by the caller's memory runtime snapshot.
#[allow(clippy::struct_excessive_bools)] // Independent switches of the shipped config.
pub struct Options {
    /// Version returned by the public status endpoint.
    pub version: String,
    /// Deny write access when the JWT subject has no stored profile.
    pub require_profile: bool,
    /// Whether SQLite mutation auditing is enabled.
    pub audit_enabled: bool,
    /// `security.trusted_proxies`: CIDRs whose forwarded client address is
    /// used as the rate-limit key.
    pub trusted_proxies: Vec<String>,
    /// `hybrid_search.quantize_to_binary` for synced vectors.
    pub quantize_binary: bool,
    /// `hybrid_search.prefilter_enabled`.
    pub prefilter: bool,
    /// The write-path conflict configuration.
    pub conflict: crate::ConflictConfig,
    /// `working_memory.ttl` after the shipped default.
    pub working_ttl: std::time::Duration,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            version: "dev".into(),
            require_profile: false,
            audit_enabled: true,
            trusted_proxies: Vec::new(),
            quantize_binary: false,
            prefilter: false,
            conflict: crate::ConflictConfig {
                enabled: false,
                ..crate::ConflictConfig::default()
            },
            working_ttl: std::time::Duration::from_hours(24),
        }
    }
}

/// Native HTTP lifecycle bound to the same embedded Store as other clients.
/// Secrets are never formatted by this owner or sent to its public status route.
pub struct Server {
    store: Arc<Store>,
    auth: auth::Auth,
    generator: EmbeddingGenerator,
    options: Options,
    limiter: middleware::Limiter,
    listener_port: std::sync::atomic::AtomicU16,
    /// Off in `symbrain memory serve` (the shipped public status route); an
    /// embedding server turns it on ([`Server::require_status_authentication`]).
    status_requires_auth: std::sync::atomic::AtomicBool,
    metrics: stats::Metrics,
}

impl Server {
    /// Creates a native owner with explicit secret material from its caller.
    ///
    /// This constructor does not resolve credentials, open another database,
    /// bind a port, spawn workers or enable writes implicitly.
    ///
    /// # Errors
    /// Rejects an empty authentication secret.
    pub fn new(
        store: Arc<Store>,
        secret: Vec<u8>,
        generator: EmbeddingGenerator,
        options: Options,
    ) -> Result<Self, StoreError> {
        if secret.is_empty() {
            return Err(StoreError::Invalid("memory HTTP secret is empty".into()));
        }
        Ok(Self {
            store,
            auth: auth::Auth::new(secret),
            generator,
            limiter: middleware::Limiter::new(
                options
                    .trusted_proxies
                    .iter()
                    .filter_map(|cidr| middleware::Cidr::parse(cidr))
                    .collect(),
            ),
            options,
            listener_port: std::sync::atomic::AtomicU16::new(0),
            status_requires_auth: std::sync::atomic::AtomicBool::new(false),
            metrics: stats::Metrics::default(),
        })
    }

    /// Tells the `Origin` check which port the listener is bound to when the
    /// caller owns the listener and calls [`Server::handle`] itself.
    /// `serve_until` does this on its own; without it no same-origin `Origin`
    /// is admitted.
    pub fn set_listener_port(&self, port: u16) {
        self.listener_port
            .store(port, std::sync::atomic::Ordering::Relaxed);
    }

    /// Makes `GET /api/status` an authenticated route like the other twelve:
    /// without a valid bearer it answers the owner's own 401, and with one the
    /// same body as the public route. `symbrain memory serve` never calls this
    /// (its status route stays public, as recorded); an embedding server that
    /// must not add an unauthenticated endpoint does.
    pub fn require_status_authentication(&self) {
        self.status_requires_auth
            .store(true, std::sync::atomic::Ordering::Relaxed);
    }
}
