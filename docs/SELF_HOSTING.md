# Self-hosting SymDesk

SymDesk can keep the vault, archived originals, index and processing queue on one always-on machine while the native Mac and iOS apps act as frontends. OCR does not have to run on that server: a MacBook or another Linux/Mac machine can lease jobs, process them with Tesseract or a local Ollama vision model, and return only the extracted text.

## Architecture

```mermaid
flowchart LR
    IOS["SymDesk for iPhone/iPad"] -->|"HTTPS + bearer token"| API["SymDesk Server"]
    MAC["SymDesk.app on MacBook"] -->|"HTTPS + bearer token"| API
    API --> VAULT["Markdown vault + originals"]
    API --> INDEX["Rebuildable FTS5 index"]
    API --> QUEUE["Durable OCR queue"]
    QUEUE -->|"lease + original"| WORKER["Mac/Linux OCR worker"]
    WORKER -->|"OCR text + engine metadata"| API
    OLLAMA["Local Ollama vision model"] --> WORKER
```

The Markdown vault and archived files remain the source of truth. SQLite is a rebuildable index. Queue records are JSON files under the hidden server-state directory, so they survive container restarts.

## Storage layout

With the supplied container, `/data` is the persistent volume:

```text
/data/
  vault/
    archive/YYYY/MM/       original uploads
    inbox/                 generated Markdown notes awaiting review
    .symdesk/server/       queue records and the server-side index
  state/                   XDG application state
    config/symingest/config.toml   IMAP mail account configuration
```

Back up the complete `/data` volume. The important user data is the readable `vault/`; the index can be rebuilt.

The IMAP mail configuration (`symdesk mail`, `symdesk events`) resolves the same way as every other absorbed store: an explicit `--config` flag wins, otherwise it follows `XDG_CONFIG_HOME` (`$XDG_CONFIG_HOME/symingest/config.toml`), falling back to `$HOME/.config/symingest/config.toml`. The container sets `XDG_CONFIG_HOME=/data/state/config`, so the file lives inside the persistent volume at `/data/state/config/symingest/config.toml` — run `symdesk doctor` to see the resolved path.

## Docker Compose

```sh
git clone https://github.com/danieljustus/symaira.git
cd symaira
export SYMDESK_SERVER_TOKEN="$(openssl rand -hex 32)"
export SYMDESK_WORKER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d symdesk-server
curl http://127.0.0.1:8787/healthz
```

The server image runs as UID 10001, drops Linux capabilities in Compose, and requires a token of at least 32 characters. If a bind mount already exists, make sure UID 10001 can write `./data`.

`SYMDESK_WORKER_TOKEN` is optional but recommended: it authorizes only the OCR worker routes (lease/download/complete/fail), not vault reads/writes or remote commands. Leave it unset to keep every credential on the legacy single-token path — see "Migrating to separate worker credentials" below.

Run a Tesseract worker beside it when the server is powerful enough:

```sh
docker compose --profile local-processing up -d
```

The profile is intentionally opt-in. On a small Raspberry Pi, leave it off and use a remote worker.

## Plain Docker

```sh
docker build -t symdesk-server .
docker run -d --name symdesk \
  --restart unless-stopped \
  -p 8787:8787 \
  -e SYMDESK_SERVER_TOKEN="$SYMDESK_SERVER_TOKEN" \
  -e SYMDESK_WORKER_TOKEN="$SYMDESK_WORKER_TOKEN" \
  -v "$PWD/data:/data" \
  symdesk-server
```

The same multi-architecture image runs on Linux `amd64` and `arm64`, including 64-bit Raspberry Pi OS and Apple-silicon container hosts.

Published Home Assistant and GHCR installs use matching release tags. For
example, app version `0.8.0` pulls `ghcr.io/danieljustus/symaira-desktop:0.8.0`;
the container workflow publishes that tag when release tag `v0.8.0` is pushed.

The GHCR image name stays `ghcr.io/danieljustus/symaira-desktop` after
the repository rename: it is a published artifact name, not a repository
URL, and existing Compose/Home Assistant deployments pull it by that
name. See `n4/decisions.md` in the rename evidence for the options and
recommendation.

## Home Assistant OS

The repository contains `repository.yaml` and the app definition under `home-assistant-addon/symdesk/`.

1. In Home Assistant, open **Settings → Apps → App store**.
2. Add `https://github.com/danieljustus/symaira` as a repository.
3. Install **SymDesk Server**.
4. Set a random `server_token` with at least 32 characters, and optionally a separate random `worker_token` (also 32+ characters) for remote OCR workers.
5. Keep **Process OCR on this server** disabled on a weak Raspberry Pi; expose port 8787 only to the trusted LAN/VPN.
6. Connect the Apple apps to `http://HOME-ASSISTANT-IP:8787` with `server_token`. Give remote workers `worker_token` instead — it cannot read or write vault files.

Home Assistant persists `/data` and supplies settings in `/data/options.json`; `symdesk serve` reads those options directly. The app supports `aarch64` and `amd64`.

## Remote OCR on a MacBook

Install `symdesk` and choose one engine.

Tesseract is predictable and lightweight:

```sh
brew install tesseract tesseract-lang poppler
symdesk worker \
  --server http://SERVER-IP:8787 \
  --token "$SYMDESK_WORKER_TOKEN" \
  --engine tesseract \
  --ocr-language deu+eng
```

Ollama can use a vision model for difficult layouts:

```sh
ollama pull gemma3
symdesk worker \
  --server http://SERVER-IP:8787 \
  --token "$SYMDESK_WORKER_TOKEN" \
  --engine ollama \
  --ollama-url http://127.0.0.1:11434 \
  --ollama-model gemma3
```

`--token` accepts either credential. Prefer `SYMDESK_WORKER_TOKEN` (or `worker_token` under Home Assistant) so a compromised worker host cannot read or write arbitrary vault files or invoke remote commands — it can only lease, download, complete and fail its own OCR jobs. `SYMDESK_SERVER_TOKEN` still works here for deployments that have not migrated yet.

PDF pages are rendered locally with `pdftoppm`; neither Ollama nor Tesseract needs access to the server filesystem. A lease expires after 15 minutes and is returned to the pending queue if a worker disappears. `--once` is useful for schedulers and debugging.

## Native server without Docker

```sh
export SYMDESK_VAULT=/srv/symdesk/vault
export SYMDESK_SERVER_TOKEN="$(openssl rand -hex 32)"
export SYMDESK_WORKER_TOKEN="$(openssl rand -hex 32)"
symdesk serve --listen 0.0.0.0:8787
```

The default bind is `127.0.0.1:8787`; listening on all interfaces must be explicit (the container sets it for you). Native TLS is available with `--tls-cert` and `--tls-key`, although a well-maintained reverse proxy or trusted VPN is usually easier. `--worker-token`/`SYMDESK_WORKER_TOKEN` is optional; see "Migrating to separate worker credentials" below.

## Memory sync through `symdesk serve` (optional, off by default)

`symdesk serve` can also serve Brain's memory HTTP API — the endpoints `symbrain memory sync --remote` talks to — on the same listener. It is a module you switch on; without it nothing changes: the memory paths are the server's ordinary `404`, no memory database or signing secret is touched, and the recorded HTTP surface is byte-identical.

| Where | How to switch it on |
|---|---|
| flag | `symdesk serve --memory` (`--memory=false` switches it off against the next two) |
| Home Assistant option | `memory_enabled: true` (a boolean; `false` switches it off against the environment) |
| environment | `SYMDESK_SERVE_MEMORY=true` (Go boolean syntax; anything else is an error, never "off") |

Precedence: an explicit flag wins, then a boolean `memory_enabled` in the options file (an explicit `false` as well: it beats `SYMDESK_SERVE_MEMORY`), then the environment; the default is off. A `memory_enabled` of another type (a string, a number, `null`) is skipped like every other option the Home Assistant options file carries (Go's decoder semantics), so it never switches the module on and leaves the decision to the environment. The module serves exactly the 13 memory paths (`/api/status`, `/api/stats`, `/api/search`, `/api/set`, `/api/list`, `/api/get`, `/api/delete`, `/api/rules`, `/api/entities`, `/api/token/revoke`, `/api/sync/changes`, `/api/sync/apply`, `/api/sync/relay`), which do not overlap with `/api/v1/*`, `/healthz` or `/s/{token}`. The memory handler is the one `symbrain memory serve` runs (same JWT secret resolution, profile roles, rate limit, CSRF, Origin and `Host` checks, bodies and errors); `tests/memory_serve_differential.rs` replays one request corpus against both and compares status, headers, bodies and the rows written.

**Separate credentials.** The memory API keeps Brain's own authentication: a JWT (`Authorization: Bearer <jwt>`, HS256, claims `jti`, `iss` = `symaira-memory`, `sub` = a profile name, `exp`) signed with the memory secret, with the role (`read`, `readwrite`, `admin`) taken from the `profiles` table of the memory database. The secret is `JWT_SECRET_KEY` if set, else the persisted `<XDG_CONFIG_HOME>/symbrain/memory/jwt.secret` (created with mode `0600` in a `0700` directory the first time the module starts; `/data/state/config/symbrain/memory/jwt.secret` in the container). `server_token`, `worker_token` and the named-user tokens are **not** accepted on the memory paths, and a memory JWT is not accepted on any `/api/v1` route; both directions are covered by negative tests in `tests/serve_memory.rs`. This tree has no command that mints a memory token: sign one with the secret above (the claim shape is the one in `tests/support/memory_serve.rs`) and revoke one with `POST /api/token/revoke`. No memory route is public. `symbrain memory serve` answers `GET /api/status` without credentials; the mounted module does not, because the self-host server adds no unauthenticated endpoint: it needs a valid memory JWT like the other twelve routes (without one: `401 {"code":"FORBIDDEN","error":"missing or invalid Authorization header"}`), and then reports `"server":"symaira-memory"`, the embedding backend and the version of the serving binary. This is the one documented difference to `symbrain memory serve` (`tests/memory_serve_differential.rs` declares it step by step); `symbrain memory sync --remote` never calls the status route and syncs against the module unchanged (`tests/serve_memory.rs`).

**Bounded like Brain.** At most 128 memory requests are handled at the same time (`symbrain memory serve` serves at most 128 connections); a memory request beyond that is dropped without a byte, as Brain drops a connection beyond its cap, and Desktop's own routes are not counted. The header-read timeout is Desktop's shared 10 s listener setting, not Brain's 5 s (see `docs/one-core/p8-serve-memory.md`).

**Loopback only (decision D6).** The first cut of this module is not a remote service. `symdesk serve` refuses to start with the module on unless the listener really is a loopback address (`127.0.0.1`, `::1`, `localhost`), and refuses it together with `--tls-cert/--tls-key`; the check names the address that was bound, so `0.0.0.0:8787`, `:8787` and `[::]:8787` are refused, whether the module was asked for by flag, environment or option. A preflight rejection creates no memory database or signing secret. A later bind failure can leave them in place, for example if the hostname does not resolve or resolves to a non-loopback address after preflight. In either case the memory API does not accept requests. There is no trusted-proxy setting in `symdesk serve` to relax this, so it is a hard rule for now. The memory handler additionally answers a request whose `Host` header is not loopback with `403 non-loopback Host header rejected`, so a reverse proxy on the same machine must forward a loopback `Host`, and a client reaches the module through an `ssh -L` tunnel or such a proxy (`symbrain memory sync --remote http://127.0.0.1:8787 --token …`). LAN, VPN and TLS access need their own reviewed step (TLS required, an allowed-host list, trusted proxies) and are not part of this release.

Consequence for containers: inside a container the usual `0.0.0.0:8787` is refused. The `compose.yaml` service `symdesk-server-memory` (`docker compose --profile memory up -d symdesk-server-memory`, instead of `symdesk-server`) therefore uses `network_mode: host` and `SYMDESK_SERVER_LISTEN=127.0.0.1:8787` (Linux hosts); it is reachable from the host only. The Home Assistant app needs `listen: 127.0.0.1:8787` with `memory_enabled`, which also closes the LAN port of the document API; use it only if something on the same host fronts the app.

**Data.** The module opens Desktop's embedded memory database (`SYMBRAIN_MEMORY_DB`, else Brain's memory path: `<XDG_DATA_HOME>/symbrain/memory/default.db`, `/data/state/symbrain/memory/default.db` in the container), the same file `symdesk` and `symbrain` use, and refuses a database written by a newer schema. It opens the store when the server starts, not on the first request, so a refused database or an unusable signing secret stops `serve --memory` before it listens. Back up the memory database and `jwt.secret` with the rest of `/data` (the Home Assistant app's cold backup covers both).

## Migrating to separate worker credentials

Existing deployments that only set `SYMDESK_SERVER_TOKEN`/`server_token` keep working with no changes and no lockout risk: every route still accepts that credential, including the worker routes. To scope worker access down:

1. Generate a second random token of at least 32 characters and set it as `SYMDESK_WORKER_TOKEN` (Compose/Docker/native) or `worker_token` (Home Assistant) alongside the existing admin token.
2. Restart the server so it picks up the new credential — it now accepts either token, but only the worker credential is limited to lease/download/complete/fail.
3. Point every remote `symdesk worker` process (and `--local-worker`, if enabled) at the new token via `--token`/`SYMDESK_SERVER_TOKEN` on the worker side.
4. Rotate the admin/client token once every worker has switched over, if desired — workers no longer need it.

There is no forced cutover: the admin/client token is always accepted on every route, so a worker can keep using it indefinitely if a separate credential is not needed.

## Connect the Apple apps

- On macOS onboarding, choose **Self-hosted SymDesk Server**. The Mac app then routes list, search, editing, document metadata, AI commands and uploads through the server API. Remote originals are cached only when opened for preview.
- On iPhone/iPad onboarding, choose **Connect to SymDesk Server**. The app downloads a compact Markdown snapshot for fast on-device search and fetches originals on demand for Quick Look.
- Tokens are stored in Apple Keychain, not UserDefaults.
- Local/iCloud mode remains available in both apps and does not require a server.

The iOS client writes through the same server API the Mac uses: a durable
on-device outbox queues note creates/updates (`PUT /api/v1/files`) and
original uploads (`POST /api/v1/ingest`), survives app termination and applies
them when connectivity returns. Writes carry a content-hash precondition, so a
note changed on another device while the phone was offline is preserved as a
"conflicted copy" sibling file instead of being overwritten. Failed and
pending writes are visible in the app (Overview banner and Settings list) with
the server's reason. Background push refresh is not implemented yet.

## Security

- Every `/api/v1` endpoint requires a bearer token; only `/healthz` is public and contains no vault details. The optional memory module adds no public route: its `GET /api/status` needs a memory JWT too (see above).
- Use a unique token with at least 32 random characters.
- An optional, separate worker token can be scoped to only the worker lease/download/complete/fail routes, so a compromised worker credential cannot read or write arbitrary vault files or invoke remote commands. See "Migrating to separate worker credentials" above.
- Vault-relative paths are canonicalized and checked against symlink/path traversal.
- Uploads are limited to 100 MiB; Markdown writes, OCR results and command output have separate limits.
- Remote CLI compatibility uses an explicit command allowlist. `serve`, `worker`, `mcp`, `ingest` with server-local paths, exports to arbitrary paths and demos cannot be invoked remotely.
- There is deliberately no permissive CORS configuration.
- Do not expose plain HTTP directly to the internet. Use HTTPS through a reverse proxy or a trusted VPN such as Tailscale/WireGuard.

This is a single-user/self-hosted security model. It does not provide tenant separation or per-user roles.

## API summary

The versioned `/api/v1` contract includes authenticated status, compressed snapshots, secure file reads/writes, multipart ingest, queue listing/retry, allowlisted commands, and worker lease/input/complete/fail endpoints. JSON fields use `snake_case`.

### Streaming AI endpoints

`POST /api/v1/ai/ask` and `POST /api/v1/ai/transform` answer with
newline-delimited JSON (NDJSON) of the same `AIEvent` types the CLI's
`ask --json` / `transform --json` emit: `answer`, `citation`, `tool` and
`done` lines. A client observes tokens as the model produces them; the
stream always terminates with a `done` event.

- **`POST /api/v1/ai/ask`** — body `{"query": "..."}`. Retrieval is scoped
  by the caller's document permissions exactly like `GET /api/v1/snapshot`:
  a user without read access to a document never receives it as context or
  as a citation. Citation paths are vault-relative and resolve through
  `GET /api/v1/files?path=...`.
- **`POST /api/v1/ai/transform`** — body `{"text": "...", "intent":
  "summarize" | "rewrite" | "continue"}`. Operates purely on the provided
  text and never touches the vault.
- **Cancellation** — a disconnecting client aborts the upstream model
  request; the handler drains and stops instead of leaving the model call
  running.
- **Rate limiting** — both endpoints share a per-source-IP bucket
  (12 requests / 30 s, blocked for 60 s) and answer `429` with `Retry-After`
  like the other throttled routes.
- **Auth** — both endpoints require the bearer token like every other
  `/api/v1` route. The model is configured server-side via the usual
  `SYMDESK_LLM_*` / `SYMDESK_OLLAMA_URL` variables or the config file;
  clients cannot override the endpoint or model.

## Performance notes

The server keeps generated snapshot JSON and gzip data in memory, while a
metadata pass detects Markdown changed outside the API. It also returns an
ETag so clients can use conditional refreshes. A filesystem watcher over the
vault tracks whether anything has changed since the last snapshot request;
when nothing has, that metadata pass is skipped entirely and the cached
payload is served straight away, so an unchanged vault costs neither a full
directory walk nor a re-parse on repeat polls. The SymDesk for iPhone/iPad
app sends the ETag it last saw as `If-None-Match` and only re-parses notes
when the server responds with a fresh snapshot instead of `304`. On an Apple
M4 Pro, the bundled 10,015-note demo vault produced a 172 KB compressed
snapshot in 194 ms on the first request and 27 ms from the warm cache;
unchanged conditional requests returned `304` in 28 ms. These numbers are an
implementation baseline rather than a hardware guarantee.

## Paperless-ngx migration boundary

SymDesk can already centralize new uploads, originals, OCR results and searchable Markdown, and `symdesk paperless import <export-dir>` migrates an existing Paperless-ngx export (manifest.json + documents) into contract-v6-compatible vault notes idempotently. IMAP mail ingestion, storage-path templating/retention rules, users/groups/document-level permissions, and expiring share links all exist; before replacing a production Paperless instance, still verify these against your specific correspondents/document-type automation and audit requirements, since full Paperless parity (e.g. a browser admin UI) is not yet reached.
