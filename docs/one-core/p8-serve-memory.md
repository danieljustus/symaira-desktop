# P8 — `symdesk serve --memory`

Status: implemented on branch `umbau/p8-serve-memory` (local commits); security review findings I1-I3, M1-M4 closed by the `P8-fix` commits (section "Review fixes" below). Spec: `plan.md` P8, `k4-server.md`, `k1-memory.md`.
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
  `SYMDESK_SERVE_MEMORY`, HA option `memory_enabled`; explicit flag > boolean `memory_enabled` (`false` too) > environment > off. The module
  opens Desktop's embedded memory store (`symdesk_service::memory_store`, the file every embedded use shares) and builds the
  owner when the server starts.

## Design decisions

* **Two authenticators.** The gate sits *outside* Desktop's `authenticate`, so Desktop never sees a memory request and the
  memory owner never sees a Desktop one. A Desktop bearer (admin, worker, named user) is not a JWT: the owner answers
  `401 {"code":"FORBIDDEN","error":"invalid or expired token"}` without Desktop's `WWW-Authenticate`. A memory JWT on
  `/api/v1/*` gets Desktop's `401 {"error":"authentication required"}` with `WWW-Authenticate: Bearer`. The negative tests
  assert *which* authenticator answered, so a 404 or a shared-credential bridge cannot pass.
* **D6, loopback only.** Refuse to start with the module on unless the *bound* address is loopback, and not with TLS
  (`check_bind`). The configured address is checked first (`check_memory_listen`), before the store, secret or worker are
  created. A preflight rejection leaves nothing behind; a later bind failure can leave the memory store or secret in place.
  The plan allows "unless a trusted-proxy setting already defined for the
  self-host server is active": there is none in `symdesk serve` (searched `crates/*/src`, compose, Dockerfile, HA add-on),
  and Brain's `security.trusted_proxies` only keys the memory owner's rate limiter, so the rule is unconditional for now.
  The owner's own loopback `Host` guard stays.
* **Eager open (deviation from `k4-server.md` §3 "lazily").** The store and the signing secret are created at start, only
  when the module is on. A newer-schema database or an unusable secret then fails `serve --memory` loudly before it listens
  instead of failing the first request, and with the module off nothing is opened or created at all (tested).
* **Version.** The status route reports the serving binary's version (`symdesk`'s), not `dev`; the differential
  normalises it.
* **Not added:** no new binary, no unauthenticated route (the mount's `GET /api/status` is authenticated, see I1), no CORS
  change, no TLS/LAN mode.

## Tests

* `crates/symdesk-cli/tests/serve_memory.rs` (20 after the review fixes; the list below is the original 13 plus the fixes' tests in "Review fixes"): module off (13 routes x GET/POST x three credentials equal the ordinary
  404, nothing created), explicit `--memory=false` beats environment and options file, module on (status, auth failures,
  role matrix, write and read back), persisted secret (`0600`/`0700`, reused on restart), Desktop admin/worker/named-user
  tokens refused by the memory owner on all 13 protected routes, memory JWTs (reader, writer, one signed with the admin token
  as secret) refused on every `/api/v1` route, loopback `Host` guard, the bind rule (`0.0.0.0`, `:0`, `[::]`, env, HA option,
  `=true`, TLS; nothing created; the same address without the module starts), loopback names and `[::1]`, malformed switch.
* `crates/symdesk-cli/tests/memory_serve_differential.rs` (1): 92 requests (all 13 routes, auth failures, role matrix,
  set/delete, sync changes/apply/relay, revocation, CORS/CSRF/Host, body limit) against `symbrain memory serve` and
  `symdesk serve --memory` on copies of Brain's oracle `seed.db`. Seven steps verify the declared status-auth difference.
  All other responses match (status, headers except framing, body modulo generated ids, wall-clock values and version),
  and both servers write the same rows.
* `crates/symdesk-protocol` unit tests of the bind rule; `serve_cli` unit tests of `memory_enabled`; `tests/cli_additions.rs`
  for the flag additions.

## Review fixes (P8-fix)

Findings of `p8-review/review.md`, with the decision taken and the test that pins it (red before, green after; logs in
`.../p8/fix-red/` and `fix-green/`).

| Finding | Decision | Test |
|---|---|---|
| **I1** public `GET /api/status` in the mount | The mount requires memory authentication on it (repo rule: no unauthenticated self-host endpoint). Done in the mount gate: `memory_mount` calls `Server::require_status_authentication()` (a default-off switch in `symbrain-memory`; `symbrain memory serve` never calls it and keeps its public route, its oracle is unchanged). Without a valid JWT the owner's own `401` answers (any method, `HEAD` included); with one, the same body as the public route. Brain's sync client (`memory sync --remote`) calls only `/api/sync/changes|apply|relay`, so it is unaffected. This is the **one** declared difference to Brain. | `serve_memory`: `module_on_answers_...`, `desktop_credentials_are_refused_...` (status included), `head_never_returns_data_...`, `brains_sync_client_syncs_against_the_mount_...` (real `symbrain memory sync` pull, push, default run against `symdesk serve --memory`; the server log shows only `/api/sync/*` with 200). Differential: 7 `gated_like` steps (no/basic/garbage/wrong-key credential, POST, HEAD, `localhost` Host) must be 200 on Brain and exactly the mount's `/api/stats` answer for the same credential; `status-reader/-writer/-nobody/-head/-post` with a JWT must be byte-identical. `symbrain-memory` unit test `status_can_be_made_an_authenticated_route`. |
| **I2** lost 128 bound | `memory_mount::MAX_CONCURRENT_REQUESTS = 128` permits (a semaphore); a memory request that finds none is answered with a `DropConnection` marker, which the front door (`serve`) turns into a connection closed without a byte, as `serve_until` drops a stream at 128 tasks. Desktop routes take no permit. The unit is the request, not the accept: the mount sees requests, and a connection serves one at a time, so a held request is a held connection. A connection that has sent no complete request head holds no permit; that case is the header-read timeout's. **Documented exception: the header-read timeout stays Desktop's shared 10 s** (Brain: 5 s). Reason: the timer runs while the request head is read, before the path is known, so it cannot differ per route on a shared listener (a different value needs a second listener), and the 10 s is the recorded setting of the document API (`HTTP_HEADER_READ_TIMEOUT`, which the HTTP-surface differential covers). D6 limits the module to loopback, so the wider slow-header window is open to processes on this machine only. The body-read timeout (30 s), the 1 MiB body limit and the rate limiter are Brain's and unchanged. | `symdesk-protocol` `memory_mount::tests::a_memory_request_over_the_bound_is_dropped_without_a_byte` (bound of one held by an authenticated body that never arrives: next memory request gets no byte, `/healthz` is served, the permit returns when the holder ends) and `the_bound_is_brains` (128). A process test at 129 is not possible from one loopback peer: the owner's rate limiter (burst 20 per peer) answers first. |
| **I3** HA `false` lost to the environment | `HomeAssistantOptions.memory_enabled` is `Option<bool>`: `Some(false)` ends the chain, as `--memory=false` does. | `an_explicit_false_in_the_options_file_beats_the_environment` (red before: the server refused the `0.0.0.0` listener, i.e. started the module); unit `options_follow_go_json_decoding`. |
| **M1** TLS preflight | Either `--tls-cert` or `--tls-key` counts as TLS in the pre-creation check. A TLS preflight rejection leaves no memory database or secret. **Residual:** the preflight can defer an unresolved hostname to bind, and a hostname that resolved can resolve differently at bind. A later bind failure or post-bind `check_bind` rejection can therefore leave the memory store or secret in place, but the API does not accept requests or announce readiness. Preventing these side effects would require binding before opening the store, which reorders shared startup. | `a_single_tls_field_is_refused_before_anything_is_created` (key only, cert only; flag and environment). |
| **M2** committed SQLite sidecars | `seed.db-shm`/`seed.db-wal` removed (runtime residue of a read-only open; not in the sealed registry). The differential reads ids from a private copy of the seed, so the source tree is never opened. | `make -C brain oracle-freeze-check`; the tree has no sidecars after the process tests. |
| **M3** HA wrong type | Kept (K4): a string/number/`null`/array `memory_enabled` is skipped like every other HA option, so it never turns the module on (fails closed); the decision then falls to the environment. | `a_wrong_typed_memory_option_is_skipped_...`, unit test. |
| **M4** routing negatives | Exactness is pinned through the process: 23 lookalikes (prefix extension, subpaths, case, percent-encoding incl. `%2F`/`%00`, `;`) are Desktop's ordinary 404 for four credentials and three methods; dot-segment and double-slash spellings get Desktop's recorded 307 to the cleaned path and the cleaned path is authenticated again; `HEAD` on all 13 routes is 401 without a body, a Desktop bearer is refused on `HEAD`; `HEAD` on write routes is 403/405; `OPTIONS` is Brain's preflight; `X-HTTP-Method-Override`, `X-HTTP-Method` and `X-Method-Override` change nothing and no row is written or deleted. | `lookalike_paths_never_reach_the_memory_owner`, `head_never_returns_data_or_skips_authentication`, `a_method_never_becomes_another_through_head_options_or_override_headers`. These pass before and after the fixes: they pin the reviewed source conclusion, not a bug. |

## Follow-ups

* Remote mode (LAN/VPN) as its own reviewed step: TLS required, allowed-Host list, trusted-proxy list, HTTPS-only clients.
* A command that mints and lists memory tokens (none exists in this tree).
* Container and HA: with the loopback rule the stock `0.0.0.0:8787` bind cannot enable the module, so the compose profile
  uses host networking and the HA option needs `listen: 127.0.0.1:8787`; revisit with the remote mode.
* Linux musl release binary with `symbrain-cli` in the closure was not built here.
* `brain/AGENTS.md` and the root `AGENTS.md` (protected) still describe Brain's memory server as loopback-only/standalone.
