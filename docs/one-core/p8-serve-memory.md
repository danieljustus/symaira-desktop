# P8 — `symdesk serve --memory`

Status: implemented on branch `umbau/p8-serve-memory` (local commits). Spec: `plan.md` P8, `k4-server.md`, `k1-memory.md`.
Gate evidence: `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/p8/`.

## What changed

* **Brain, additive only** (`symbrain-memory`, `symbrain-cli`; `symbrain memory serve` behaves as before, its oracles are
  unchanged): `http::Server::handle` is public and generic over the request body (`serve_until` still passes hyper's
  `Incoming`), `http::{Reply, ReplyBody, is_memory_route}` are exported, `Server::set_listener_port` lets an embedding owner
  tell the `Origin` check its port, and `symbrain_cli::memory_http_server(store, version)` exposes the one assembly of the
  owner (`memory_cli::serve::build`: JWT secret chain, profile/role rules, configured options). Desktop reuses all of it;
  nothing of the 13 routes is re-implemented.
* **`symdesk-protocol` `memory_mount`:** `PreparedServer::with_memory(server)`. At `serve()` time the router is wrapped by a
  gate in front of all Desktop layers; the gate answers `is_memory_route(path)` through `Server::handle` (connect info gives
  the peer for the owner's rate limiter) and forwards everything else untouched. Without `with_memory` the router is the
  recorded one: no gate, no route.
* **`symdesk serve`:** `--memory` (declared as a flag addition in `cli-additions.json`, see `docs/rust-port/cli-additions.md`),
  `SYMDESK_SERVE_MEMORY`, HA option `memory_enabled`; explicit flag > `memory_enabled: true` > environment > off. The module
  opens Desktop's embedded memory store (`symdesk_service::memory_store`, the file every embedded use shares) and builds the
  owner when the server starts.

## Design decisions

* **Two authenticators.** The gate sits *outside* Desktop's `authenticate`, so Desktop never sees a memory request and the
  memory owner never sees a Desktop one. A Desktop bearer (admin, worker, named user) is not a JWT: the owner answers
  `401 {"code":"FORBIDDEN","error":"invalid or expired token"}` without Desktop's `WWW-Authenticate`. A memory JWT on
  `/api/v1/*` gets Desktop's `401 {"error":"authentication required"}` with `WWW-Authenticate: Bearer`. The negative tests
  assert *which* authenticator answered, so a 404 or a shared-credential bridge cannot pass.
* **D6, loopback only.** Refuse to start with the module on unless the *bound* address is loopback, and not with TLS
  (`check_bind`). The configured address is judged first (`check_memory_listen`), before the store, secret or worker are
  created, so a refusal leaves nothing behind. The plan allows "unless a trusted-proxy setting already defined for the
  self-host server is active": there is none in `symdesk serve` (searched `crates/*/src`, compose, Dockerfile, HA add-on),
  and Brain's `security.trusted_proxies` only keys the memory owner's rate limiter, so the rule is unconditional for now.
  The owner's own loopback `Host` guard stays.
* **Eager open (deviation from `k4-server.md` §3 "lazily").** The store and the signing secret are created at start, only
  when the module is on. A newer-schema database or an unusable secret then fails `serve --memory` loudly before it listens
  instead of failing the first request, and with the module off nothing is opened or created at all (tested).
* **Version.** The public status route reports the serving binary's version (`symdesk`'s), not `dev`; the differential
  normalises it.
* **Not added:** no new binary, no unauthenticated Desktop route (the memory owner's `GET /api/status` is the one public
  memory route, as in `symbrain memory serve`), no CORS change, no TLS/LAN mode.

## Tests

* `crates/symdesk-cli/tests/serve_memory.rs` (13): module off (13 routes x GET/POST x three credentials equal the ordinary
  404, nothing created), explicit `--memory=false` beats environment and options file, module on (status, auth failures,
  role matrix, write and read back), persisted secret (`0600`/`0700`, reused on restart), Desktop admin/worker/named-user
  tokens refused by the memory owner on all 12 protected routes, memory JWTs (reader, writer, one signed with the admin token
  as secret) refused on every `/api/v1` route, loopback `Host` guard, the bind rule (`0.0.0.0`, `:0`, `[::]`, env, HA option,
  `=true`, TLS; nothing created; the same address without the module starts), loopback names and `[::1]`, malformed switch.
* `crates/symdesk-cli/tests/memory_serve_differential.rs` (1): 82 requests (all 13 routes, auth failures, role matrix,
  set/delete, sync changes/apply/relay, revocation, CORS/CSRF/Host, body limit) against `symbrain memory serve` and
  `symdesk serve --memory` on copies of Brain's oracle `seed.db`: every response identical (status, all headers but framing,
  body modulo generated ids, wall-clock values and the version) and the rows both wrote equal.
* `crates/symdesk-protocol` unit tests of the bind rule; `serve_cli` unit tests of `memory_enabled`; `tests/cli_additions.rs`
  for the flag additions.

## Follow-ups

* Remote mode (LAN/VPN) as its own reviewed step: TLS required, allowed-Host list, trusted-proxy list, HTTPS-only clients.
* A command that mints and lists memory tokens (none exists in this tree).
* Container and HA: with the loopback rule the stock `0.0.0.0:8787` bind cannot enable the module, so the compose profile
  uses host networking and the HA option needs `listen: 127.0.0.1:8787`; revisit with the remote mode.
* Linux musl release binary with `symbrain-cli` in the closure was not built here.
* `brain/AGENTS.md` and the root `AGENTS.md` (protected) still describe Brain's memory server as loopback-only/standalone.
