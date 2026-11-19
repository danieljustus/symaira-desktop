# K4 — One self-hosted server

Status: design inventory (package I3). Base `8ef52ba83`. Contract §10 step 4: "one
self-hosted server"; plan wording: "memory sync runs through `symdesk serve`".
"Verified" = read in this tree; nothing was run against a live server.

## 1. Recommendation (one paragraph)

Run Brain's memory HTTP/sync API **inside `symdesk serve` as an opt-in module on the same
listener**, keeping the memory routes at their existing paths (`/api/sync/*`, `/api/set`,
…; they do not overlap with `/api/v1/*`, `/healthz`, `/s/{token}`) and keeping the memory
module's **own** JWT authentication, so existing `symbrain memory sync --remote` clients,
tokens and tunnels keep working and Desktop's 21-route frozen surface is untouched when
the module is off (default). Do **not** reconcile the two auth models in this step and do
**not** relax the module's loopback-only guards silently: the memory server is
loopback-only by construction today (`serve_until` rejects non-loopback listeners; a
non-loopback `Host` header is answered `403`), and `symdesk serve` is routinely bound to
`0.0.0.0` (Docker, Home Assistant). Exposing memory there is a new threat model and
needs an explicit switch and a decision (D6). `symbrain memory serve` stays as the
standalone entry for Brain-only users. Build it last: K1 (library link) and K2 (one
workspace) remove most of the dependency risk first.

## 2. What servers exist today (verified)

### 2.1 `symdesk serve` — document API and OCR worker host

* Command `symdesk serve` (`crates/symdesk-cli/src/serve_cli.rs`): flags `--listen`
  (default `127.0.0.1:8787` via `SYMDESK_SERVER_LISTEN`, :254), `--token`/
  `SYMDESK_SERVER_TOKEN`, `--worker-token`/`SYMDESK_WORKER_TOKEN`, `--tls-cert`/
  `--tls-key` (built-in TLS; the built-in local worker refuses a custom TLS listener,
  :324), `--local-worker`, `--worker-engine`, `--ollama-url/-model`, `--ocr-language`
  (`deu+eng`). The Home Assistant options file `/data/options.json` overrides defaults
  but never explicit flags (header comment :1-14).
* Server code: `crates/symdesk-protocol/src/lib.rs` (axum 0.8, hyper 1.12, tokio) with a
  Go-ServeMux emulation layer (`go_http::serve_mux`, path cleaning, 404/405 before
  authentication). Routes (`lib.rs:847-890`): `GET /api/v1/status`, `/snapshot`,
  `/files` (GET/PUT), `/jobs`, `POST /jobs/retry`, `POST /command`, `POST /ai/ask`,
  `POST /ai/transform`, worker `GET /worker/input`, `POST /worker/{lease,complete,fail}`,
  `POST /ingest` (multipart), notebooks (2), shares (4), `GET /healthz`, `GET /s/{token}`
  — **21 recorded routes** (`provenance.json` `surface_counts.selfhost_http_routes = 21`,
  `testdata/port/http/routes.json`).
* Auth (`lib.rs:~900-1005`): `Authorization: Bearer <token>`; roles `admin` (server
  token), `worker` (worker token, worker routes only), and **named users**
  (`.symdesk/users.json` in the vault, sha256 token hashes, per-user roles, allowed
  routes limited by `named_user_route_allowed`); constant-time compares; failed-auth
  rate limiting; `WWW-Authenticate: Bearer`. Tokens ≥ 32 chars are required by Docker/
  compose/HA docs (`docs/SELF_HOSTING.md:50,88`).
* Data: the Markdown vault (`SYMDESK_VAULT`, `/data/vault`), the sidecar SQLite and
  the OCR queue under XDG state (`/data/state` in the image).
* Packaging: `Dockerfile` (builds `-p symdesk-cli --bin symdesk --locked`, UID 10001,
  `SYMDESK_SERVER_LISTEN=0.0.0.0:8787`, `XDG_DATA_HOME=/data/state`,
  `XDG_CONFIG_HOME=/data/state/config`, healthcheck `/healthz`), `compose.yaml`
  (`symdesk-server` + optional `symdesk-local-worker`, port `8787:8787`, volume
  `./data:/data`), `home-assistant-addon/symdesk/config.yaml` (options `server_token`,
  `worker_token`, `listen: 0.0.0.0:8787`, `vault`, `local_processing`, `worker_engine`,
  `ollama_*`; `backup: cold`; ports `8787/tcp`).
* Clients find it by **URL + token typed or pasted by the user**: macOS
  `OnboardingView.swift:385-395` (token ≥ 32 chars), iOS `MobileRootView.swift:1077-1141`,
  persisted as a server vault entry (`VaultRegistry.swift:22`, `DeskCore.swift:1003-1117`);
  remote OCR workers: `symdesk worker --server <url> --token …`. There is no discovery
  (no mDNS) — **unverified** beyond these grep hits.
* Frozen: `testdata/port/http/{routes,http-surface-process,representative}.json`; replay
  `cargo test -p symdesk-cli --test http_surface --locked` (4 tests, 4 retries,
  `frozen-contract.json`) covering "21 routes x 3 credentials x 8 methods, ServeMux path
  cleaning, auth/rotation/named users, files and preconditions, shares, AI against a
  fake provider, Host/Origin/body limits/timeouts/shutdown, TLS and serve flag
  precedence" (retired-live-differential note in `frozen-contract.json` "retired").
  `/api` and `/api/../healthz` are recorded 404/cleaning cases (`http-surface-process.json`).

### 2.2 Brain memory server — `symbrain memory serve`

* Command: `symbrain memory serve [--port <n>] [--db <path>]`, default port **48787**
  (moved off 8787 because Readarr owns it, #996), "always bound to 127.0.0.1; never
  exposed on a non-loopback address"; startup refused when another process serves the
  port on `[::1]` or the wildcard (`brain/rust/symbrain-cli/src/memory_cli/serve.rs:23-37`;
  `symbrain-memory/src/http/server.rs:20-23,97-110`, `port_guard.rs`).
* Library: `symbrain_memory::http::{Server, Options}` (hyper 1.12 `http1` + tokio,
  128 connection cap, 5 s header-read timeout, graceful shutdown;
  `http/server.rs:30-75`). `Server::new(store, secret, generator, options)` makes the
  owner explicit and "does not resolve credentials, open another database, bind a port"
  (`http/mod.rs:70-106`). The handler is `pub(super) async fn handle(self: Arc<Self>,
  request: Request<Incoming>, peer: IpAddr)` (`http/routes.rs:43`) — **not public and
  tied to `hyper::body::Incoming`**.
* Routes (`http/routes.rs:11-39`): `/api/status` (public), `/api/stats`, `/api/search`,
  `/api/set`, `/api/list`, `/api/get`, `/api/delete`, `/api/rules`, `/api/entities`,
  `/api/token/revoke`, `/api/sync/changes`, `/api/sync/apply`, `/api/sync/relay`.
  Write routes need role `readwrite|admin`.
* Auth (`http/auth.rs`): `Authorization: Bearer <HS256 JWT>`, claims `jti, iss =
  "symaira-memory", sub, exp`; secret resolution `servers`-config reference →
  `JWT_SECRET_KEY` → persisted `<config>/symbrain/memory/jwt.secret` (or legacy
  `symmemory/`) → freshly generated 32 bytes, file `0600` in `0700` dir
  (`memory_cli/serve.rs:257-330`); profile roles in the `profiles` table; revocation list
  in `jwt_revocations` + memory; rate limiter keyed by peer/trusted-proxy CIDRs; CSRF,
  Origin and **loopback-Host** checks (`routes.rs:55-100`: a non-loopback `Host` → `403
  non-loopback Host header rejected`).
* **Token issuance is not found in this tree**: no `memory token` verb
  (`memory_cli.rs:91-103`), nothing in `README.md`/`MEMORY-SYNC-MIGRATION.md` that mints a
  JWT (only `--token`/`$SYMBRAIN_MEMORY_SYNC_TOKEN` consumption). **Unverified** how
  tokens were created for the legacy runtime; K4 must define issuance.
* Client side: `symbrain memory sync --remote <url> [--pull] [--push] [--token]
  [--encrypted-relay --relay-passphrase]` (`MEMORY-SYNC-MIGRATION.md:12-40`); remote URL
  must be `https`, or `http` for loopback, else `--allow-insecure-http`
  (`memory_cli/sync_url.rs:701-770`); documented deployment = ssh tunnel to the remote's
  loopback port + LaunchAgent every 6 h (`MEMORY-SYNC-MIGRATION.md` "Current state").
  There is no config key for the remote (grep of `config_schema.rs`: none) — clients
  find the server by CLI flag/plist only.
* Data: the memory SQLite (`default.db`, §K1 5.1) — same file as the gateway and CLI;
  sync state in `sync_state`/oplog tables (migrations 004, 023).
* Frozen (Brain): sealed groups `memory-sync-oracle` (client observations vs scripted
  fake servers) and `memory-native-oracle` (CLI incl. `serve`), tests
  `symbrain-cli/tests/memory_serve_oracle.rs`, `memory_sync_fidelity.rs`; gate `make
  -C brain memory-oracle-check`.

## 3. What merging requires

| Area | Requirement | Risk |
|---|---|---|
| Mounting | Expose a public, body-generic entry point from the memory crate (`pub async fn handle<B>(…)` or a `tower::Service`) instead of the private `Request<Incoming>` handler; mount it on the axum router as a fallback for **exactly** the 13 memory paths when the module is enabled. Do not register them inside `router()` (that would change the recorded route table and `selfhost_http_routes`) | changes a Brain crate API only additively; hyper/axum body types must be bridged (both hyper 1.12) |
| Disabled default | With the module off, every recorded Desktop response (`/api/...` 404s, 405s, path cleaning) stays byte-identical | verified by `http_surface` replay |
| Auth | Keep two authenticators: Desktop's bearer/admin/worker/named-user layer for `/api/v1/*`; the module's JWT layer for the memory paths (bypass Desktop's `authenticate` for those paths only). A Desktop admin token must **not** implicitly open memory (separate credential classes: Desktop `worker` token cannot reach memory either) | two systems in one process; a mounting mistake would expose memory to the wrong credential — needs negative tests (admin token → 401 on memory routes and vice versa) |
| Loopback guard | Today hard-coded (listener check, Host check, CSRF/Origin). In `symdesk serve` the listener is often `0.0.0.0`. Either (a) keep the guard: module only answers requests whose peer and Host are loopback — useful only with a local reverse proxy/tunnel — or (b) add an explicit `--memory-remote` mode that requires TLS (`--tls-cert/--tls-key`) or a trusted-proxy list, an allowed-Host list, and HTTPS-only clients | **decision D6**; (b) widens exposure of memory content (including entity graph and relay payloads) beyond the contract's current default-deny posture |
| Config | `serve` flag/env/options file precedence is itself frozen ("serve flag precedence" cases). Add the module only via **new** flags/env (`--memory`, `SYMDESK_SERVE_MEMORY`) and new HA option `memory_enabled`; never change an existing default. HA schema/options and `docs/SELF_HOSTING.md` need entries | the options-file reader decodes with Go semantics (wrong types skipped); new key must follow that |
| Ports | One listener, default `127.0.0.1:8787` for Desktop (frozen); memory clients point `--remote` at the same host:port. `symbrain memory serve` keeps 48787 | the Readarr/8787 conflict that moved Brain to 48787 (#996) still applies to Desktop's default — out of scope, noted |
| Data/state | Memory DB and `jwt.secret` live under XDG data/config: in the image `/data/state` and `/data/state/config` (already a volume, UID 10001). Open the store lazily (first memory request), not at start-up | with the module on, backups must include the memory DB (`docs/BACKUP.md` "PRECIOUS") and the JWT secret; HA `backup: cold` covers `/data` |
| Docker image / HA add-on | `Dockerfile` builds only `symdesk`; with K2 the memory crate is in the same build. No new binary. Image size grows by the memory crate closure (no new native deps beyond bundled SQLite already present). `compose.yaml`: optional env `SYMDESK_SERVE_MEMORY`, same `8787` | image build cache invalid after K2 (lock changes) |
| Runtime sharing | Desktop's server owns a multi-thread tokio runtime (`tokio` features incl. `rt-multi-thread`, `signal`); the memory crate's `serve_until` takes an external listener and shutdown future ("The owner supplies the existing runtime", `http/server.rs:8-14`) — designed for embedding | verified by doc comment; the `run_loopback` convenience owns its own runtime and must not be used |
| Observability | The module logs through its own `slog`-style sink (`http/log.rs`); route it to Desktop's logger or accept two formats | cosmetic |
| Frozen Desktop surface | none changes while disabled; new tests (new files) cover the enabled mode | none |
| Frozen Brain surface | `memory-native-oracle` includes `serve` flag/bind behaviour of `symbrain memory serve`, which is unchanged | none if the library change is additive |

## 4. Alternatives considered

1. **Reverse proxy in front of two processes** (Caddy/nginx: `/api/v1/*` → symdesk,
   `/api/*` → `symbrain memory serve`). Zero code, but it is two servers again — it does
   not remove the "runtime seam" the contract names, and the memory server is
   loopback-only, so the proxy would need to be local (acceptable for self-hosters,
   not a product answer).
2. **Re-implement memory sync routes inside `symdesk-protocol`** on Desktop's auth.
   Rejected: duplicates ~4,400 lines of sealed behaviour (`http/*.rs`) and the sync
   fidelity rules; breaks "one implementation" of the sync protocol.
3. **Prefix mount** (`/api/memory/...`). Cleaner routing, but existing
   `--remote` clients and tunnels would break; whether the sync client supports a base
   path in `--remote` is **unverified**.
4. **Chosen:** original paths, separate authenticators, opt-in.

## 5. Interaction with K1/K2/K3 and R4

* Needs K1's library link and K2's aligned dependencies (same `hyper`, `tokio`,
  `rusqlite`); without K2 the module cannot be linked into `symdesk` at all.
* Independent of K3: MCP is stdio, the server is HTTP. They meet only in the profile
  (a `desk` profile entry never enables a network listener).
* R4 (managed manifest): unaffected; `symdesk serve`'s binary is not a manifest entry.
  The Docker image/Homebrew bundle must ship the single binary regardless.

## 6. Verification plan

1. Prototype in a scratch branch: expose the handler, mount as fallback, run the
   existing `memory_serve_oracle` request corpus against `symdesk serve --memory`
   on loopback and compare bodies with `symbrain memory serve` (differential, no
   fixture edits).
2. Negative tests: Desktop admin/worker/named-user tokens against memory paths and a
   JWT against `/api/v1/*`; non-loopback `Host`; TLS-only mode.
3. Gates: `make port-contract` (must stay untouched), `cargo test -p symdesk-cli --locked
   --test http_surface`, `make -C brain memory-oracle-check`, container build
   (`.github/workflows/container.yml`), HA add-on lint.
