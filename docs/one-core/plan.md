# One core — implementation plan (stage 4 "seams in the Rust core")

Package I3 output. Base `8ef52ba83`. Inputs: [k1-memory.md](k1-memory.md),
[k2-workspace.md](k2-workspace.md), [k3-mcp.md](k3-mcp.md), [k4-server.md](k4-server.md).
Contract: `docs/product-boundaries.md` §10 step 4. This file orders eight packages; each is
one reviewable PR/commit set and ends with exact, existing make targets.

## 0. Findings that shape the order

1. **K1 cannot wait for K2, and K2 cannot start with the join.** The memory library cannot
   be linked into Desktop until `rusqlite` is aligned (hard `links="sqlite3"` error,
   reproduced), and CoreKit pins `=0.41.1` (v0.23.0 and v0.23.1) → Brain moves, in its own
   workspace, before any join. A path dependency also needs `exclude = ["brain"]` in the
   Desktop root (reproduced). Both are small, K1-driven, and make the later join easier.
2. **`preserve_order` is the real K2 risk** (52 of 70 non-test Brain `json!` objects are
   not alphabetical; the sealed gateway `initialize` fixture is sorted while its literal
   is not; Desktop has 55 of 109 order-dependent objects). Decide once, find the failures
   mechanically in a probe, fix Brain before the join.
3. **Release `panic`**: Brain's gateway survives handler panics only because release
   builds unwind; a naive join under Desktop's `panic="abort"` loses that silently.
4. **K3 needs no K1/K2** (spawned worker) but has two defects to resolve in the same
   package: `vault_health` collision (gateway refuses to start) and `desk_related`
   bypassing the memory profile.
5. **K4 depends on K1+K2** (same crate graph, one runtime) and contains the only new
   security decision (network exposure of memory).
6. **Frozen fixtures are never edited.** All packages keep `make port-contract` (Desktop)
   and `make -C brain oracle-freeze-check` (Brain) untouched; the only deliberate
   re-seal in the whole programme is R4 (managed manifest, after a published unified
   release).

## 1. Order

```
P1 brain: memory entity API  ─┐
P2 brain: rusqlite =0.41.1   ─┼─► P3 desktop: embedded memory port (opt-in) ─► P4 default flip + #1403 close
                              │
P5 brain: preserve_order probe + independence ─► P6 workspace join ─► P8 symdesk serve --memory
P7 brain: `desk` alias in gateway (independent; may run after P2)
R4 (out of plan): re-seal managed manifest after the unified release (needs P7)
```

Parallelism: P1/P2/P5/P7 touch only `brain/` and are file-disjoint (P1 `symbrain-memory`,
P2 `brain/Cargo.*`, P5 sources with literals, P7 policy/gateway/cli); run them as
separate worktrees but merge serially. P3 needs P1+P2. P6 needs P2+P5 (P3 recommended).
P8 needs P6.

## 2. Packages

### P1 — Memory crate: entity API (K1 prep) — `brain/` only

* Scope: `brain/rust/symbrain-memory/src/{entity.rs or new entity_api.rs, lib.rs}`; a
  public DB-path resolver (today `memory_cli::resolve_db_path` is `pub(crate)` in
  `symbrain-cli`; `symbrain_core::paths::memory_data_dir()` is already public — move the
  config-file `database` lookup and env override next to it, `symbrain-core/src/paths.rs`).
  New, additive methods: `Store::entity_by_name`, `Store::ensure_entity(name, type,
  actor)` (with the `entity_create` audit row), `Store::relate_named(from, relation, to,
  actor)` that resolves existing ids (fixes the FK hazard of `Store::relate`,
  `entity.rs:163-177`, **without changing `relate`**).
* Gates: `make -C brain rust-check memory-oracle-check` ; `make -C brain
  oracle-freeze-check`; assert `git diff --name-only <base> HEAD --
  brain/rust/*/tests/fixtures brain/scripts/oracle-freeze` is empty.
* Fixtures: none touched. New unit tests: relate on an entity created by `link_bytes`
  (UUID id) and by sync (stable id), ensure idempotence, alias resolution.
* Risks: the legacy `entity add` semantics (type default, duplicate handling) are
  unverified; the Go `entity` commands are gone — define behaviour by the 30 recorded
  calls in `testdata/port/ai/compose-memory.json` (read-only reference).

### P2 — Align `rusqlite` (K2-S2) — `brain/` only

* Scope: `brain/Cargo.toml` `rusqlite = { version = "=0.41.1", features = ["bundled",
  "functions"] }` (+`hooks` stays in `symbrain-usage`), `brain/Cargo.lock`
  (`cargo update -p rusqlite --precise 0.41.1`), close Dependabot #1087 (→0.43); note in
  `brain/CHANGELOG`-style docs. First step is a spike: `cargo check -p symbrain-memory -p
  symbrain-usage` in a scratch copy (compile compatibility with 0.41.1 is **unverified**).
* Gates: `make -C brain rust-check parity-smoke init-differential memory-oracle-check
  usage-oracle-check rust-audit rust-deny`.
* Fixtures: none expected. Watch `symbrain-memory/src/db_oracle_tests.rs` and
  `go_open_failure` (SQLite error-code strings). Both bindings bundle SQLite 3.54.1.
* Alternative (decision D5): wait for a CoreKit tag with `rusqlite 0.42`, re-pin both.

### P3 — Desktop: embedded memory port, opt-in (K1) — `symaira-desktop` root

* Scope: root `Cargo.toml` `exclude = ["brain"]`; `crates/symdesk-service/Cargo.toml`
  path dependency on `../../brain/rust/symbrain-memory` behind cargo feature
  `embedded-memory` (default off); new `memory_port.rs` (trait + `ProcessPort` wrapping
  today's functions untouched) and `memory_store.rs` (`EmbeddedPort`); selection
  `SYMDESK_MEMORY=process|embedded|auto` (default `process`); provenance metadata on
  `set` (`source`, `source_ref`, `fact_sha256`); lazy open; `Cargo.lock` (+9 packages,
  `zeroize 1.9.1`); `deny.toml` entries for the new crates.
* Gates: `make port-contract`; `cargo test -p symdesk-service -p symdesk-core -p
  symdesk-contacts -p symdesk-cli --locked` incl. `compose_memory`, `compose_probe`,
  `memorylink_contracts`, `cli_bodies`, `cli_ingest_bodies`, `cli_admin_bodies`,
  `ask_agent`, `mcp_protocol`, `mcp_representative`; `make rust-check rust-lint
  rust-test rust-security`.
* Fixtures: none edited, counts in `scripts/rust-port/frozen-contract.json` unchanged.
  New tests live in new files: differential of the 30 compose calls (values only),
  PII redaction through the embedded `set`, concurrency (two processes), schema
  forward-open.
* Risks: link-time/compile compat of the crate under Desktop's feature set
  (`preserve_order` applies to it; harmless, decode-by-key); migration of the shared DB
  by a different crate version (unverified downgrade behaviour); cost of the first open on a
  large DB (WAL + migration check; unmeasured).

### P4 — Flip default, close desktop#1403 — `symaira-desktop`

* Scope: default `auto`; `crates/test-support/process_env.rs` `isolated_env` sets
  `SYMDESK_MEMORY=process` (same device as `SYMDESK_PRE_RUST_BACKUP=off`, no fixture
  byte changes); new additive command (e.g. `symdesk memory status`) declared in
  `crates/symdesk-cli/assets/cli-additions.json` and `tests/cli_additions.rs` `DECLARED`
  (`docs/rust-port/cli-additions.md`); Swift: Discover card and `ManagedTool` entry stop
  pointing at the archived repo/tap (`DiscoverView.swift:410-418`,
  `DeskCoreModels.swift:143`), read the new status; `README.md:21`, `docs/BACKUP.md`
  corrections.
* Gates: `make port-contract` (unchanged), Desktop CI Swift jobs (no Swift target in
  the Makefile; job names unverified), new tests for `auto` fallback order.
* Fixtures: **doctor stays as recorded** (`cli-admin-bodies-process.json` pins
  `symmemory: not found…`, hint `brew install danieljustus/tap/symmemory`). Closing
  #1403's "doctor gives a working hint" requires a fixture exception — decision D3.
* Release gate: only in the unified release (contract: Desktop without Brain must
  still work → `auto` must degrade to "memory unavailable", never fail).
* Status (2026-11-21): implemented on the local branch `umbau/p4-memory-default` (not pushed); see
  `k1-memory.md` §11.0. D3 stays at its default: doctor unchanged, status through `symdesk memory status`.

### P5 — `preserve_order` probe and Brain independence (K2-S0/S1) — `brain/` only

* Scope: (a) probe branch enabling `preserve_order` in `brain/Cargo.toml`, run the Brain
  gates with `--no-fail-fast`, record the failure list in
  `docs/one-core/preserve-order-probe.md`; (b) fix by editing **source** (alphabetical
  literals, sorted writers, ordered structs; `symaira-cutover` output made explicit
  because `brain/browse` shares it); never touch a sealed fixture.
* Gates: `make -C brain rust-check parity-smoke init-differential memory-oracle-check
  gateway-oracle-check mcp-oracle-check cli-oracle-check`; the probe re-run reports
  zero failures with the feature on.
* Fixtures: none re-sealed (a failing sealed test means the source is wrong).
* Risks: `Value` pass-through sites whose Go behaviour was "sorted map" vs "raw
  passthrough" need per-site reading (unverified count); settings writers in
  `symbrain-harness`/`symbrain-skills` have user-visible file bytes.

### P6 — Workspace join (K2-S3..S5) — repository root + `brain/`

* Scope: root `members` += `brain/rust/*`; `[workspace.dependencies]` union
  (rusqlite with defaults + `bundled,functions`; `cap-std` defaults; `toml_edit
  =0.25.19` pin); `[workspace.package] version = "0.16.1"` only for inheriting crates;
  `panic` key removed (unwind, D2) + release-profile panic test; `exclude =
  ["brain/browse","brain/fuzz","fuzz"]`; delete `brain/Cargo.toml`/`Cargo.lock`; merge
  `deny.toml` and `.cargo/audit.toml`; `brain/Makefile` bodies retargeted (names
  kept); `.github/workflows` paths; canary test for `serde_json` ordering.
* Gates (all must pass on the same commit): `make port-contract`; `make rust-gates`;
  `make -C brain rust-check parity-smoke init-differential oracle-freeze-check
  oracle-freeze-selftest workflow-policy-check`; `cargo metadata --locked --offline`;
  `make -C brain rust-audit rust-deny` or their merged successors; test PR shows all
  required contexts (`lint`, `Rust`, Brain contexts).
* Fixtures: none re-sealed; the sealed set is read by path from `brain/` unchanged.
* Risks: Brain resolves to 36 different crate versions (`toml_edit` patch downgrade,
  `serde_json 1.0.154`, `ureq-proto`, …) → run `skills-config-toml-oracle-check
  usage-oracle-check` explicitly; CI duration; self-hosted macOS runner offline.

### P7 — Gateway alias `desk` (K3) — `brain/` only

* Scope: `symbrain-policy` (`SERVER_DESK`, `CORE_SERVER_ALIASES` 6→7, `DESK_TOOLS`
  universe, evaluator arm = allowlist-only like operate/scope), `symbrain-gateway`
  (`desk_related` rule, rename `vault_health`→`desk_vault_health`),
  `symbrain-cli/src/mcp_cli.rs` (`BUNDLED_WORKERS` += `desk` → `symdesk mcp`,
  `--allow-write` only for write-class allowlists, per-alias call timeout, optional
  `servers.desk.vault`), `symbrain-broker/src/locate.rs` bundled list += `symdesk`.
  New test files + new oracle registry group for desk (do not edit sealed groups).
* Gates: `make -C brain policy-oracle-check catalog-oracle-check gateway-oracle-check
  mcp-oracle-check broker-oracle-check cli-oracle-check rust-check parity-smoke
  init-differential`; Desktop `make port-contract` unchanged; scripted smoke
  (`initialize`, `tools/list`, `tools/call desk_status`).
* Fixtures: none edited; `init` templates stay free of `desk` so `init_differential`
  is unchanged. Migration note for profiles that already use a foreign alias `desk`.
* Risks: broker handshake against `symdesk mcp` unverified; call timeout; amendment of
  `brain/AGENTS.md` ("not a generic MCP hub", ~l.30-36) for the coordinator.

### P8 — `symdesk serve --memory` (K4) — repository root

* Scope: public body-generic handler in `symbrain-memory::http`; fallback mount for the
  13 memory paths in `symdesk-protocol`/`serve_cli.rs`; new flag/env/HA option
  `memory_enabled`; separate authenticators with negative tests; TLS/trusted-proxy
  switch per D6; docs `docs/SELF_HOSTING.md`, compose, HA `config.yaml`; container
  build.
* Gates: `make port-contract`; `make http-surface-differential` (= `cargo test -p
  symdesk-cli --test http_surface --locked`); `make -C brain memory-oracle-check`; a
  differential of `memory_serve_oracle` requests against both servers; container
  workflow.
* Fixtures: none edited; module off by default.

## 3. Decisions for Daniel (recommended defaults)

| # | Question | Default |
|---|---|---|
| D1 | `serde_json` `preserve_order` in the joined workspace | **On** (Desktop convention); Brain made independent in P5 |
| D2 | Joined release profile `panic` | **unwind** (drop `panic="abort"`), keeping lto/strip; `browse` stays abort |
| D3 | `symdesk doctor` still prints the legacy `symmemory` line/hint (frozen) | **Yes, keep it** and add status via a new declared command; lift the freeze for doctor only if you want #1403's doctor-hint acceptance met literally |
| D4 | Name of Desktop's `vault_health` in the unified entry (credential `vault_health` also retained) | **`desk_vault_health`** in the Brain entry; `symdesk mcp` unchanged |
| D5 | rusqlite alignment direction | **Brain → `=0.41.1` now**; revisit with a CoreKit tag later |
| D6 | May memory sync be reachable through `symdesk serve` beyond loopback (LAN/VPN, TLS)? | **Not in P8's first cut**: loopback/trusted-proxy only; remote mode as a separate reviewed step with TLS required |

D1, D2, D5 are technical and proceed on the defaults unless you object; D3, D4, D6
change product-visible behaviour or exposure.

## 4. R4 (managed manifest) — how it interacts

`brain/rust/symbrain-managed/assets/manifest.json` still lists `symdesk` (v0.13.2) and
`symbrowse` (v0.16.0, optional) as foreign cores. Package **R4** removes them and must
**re-seal `rust/symbrain-cli/tests/fixtures/managed_manifest.json` (group
`managed-manifest-testdata`) and `rust/symbrain-managed/tests/fixtures/oracle_expectations.json`
(group `managed-oracle`)** with `make -C brain oracle-freeze-seal`, review the
`rust_differential_go.{darwin,linux}.json` transcripts that mention
`home/.symaira/bin/symdesk[.provenance.json]`, `scripts/rust-differential.py:601-603`,
`setup_fix_native.rs:23` and `setup_modules_deprecation.rs:27`, then run `make -C brain
managed-oracle-check oracle-freeze-check rust-check parity-smoke init-differential`.
Constraints from this plan: (i) P7 must ship the `desk` worker lookup next to `symbrain`
first, otherwise removing the entry leaves no `symdesk`; (ii) the `symbrowse` entry pins a
**published** release's sha256 — R4 cannot precede the first unified release (inventory
risk 8); (iii) P1–P6 and P8 do not touch the manifest; (iv) P3/P4's removal of the
sibling-`symmemory` probe is independent of the `symdesk` manifest entry.

## 5. What was not verified (carried into the packages)

Compile compatibility of `symbrain-memory`/`symbrain-usage` with `rusqlite 0.41.1`;
legacy `entity` command semantics and default depth; downgrade behaviour of the memory
migration runner; the live broker↔`symdesk mcp` handshake and tool durations vs the 30 s
call timeout; per-site `Value` order dependence in Brain beyond the `json!` literals
scanned; JWT issuance for memory sync; whether a CoreKit tag with `rusqlite 0.42` is
planned; Swift test target names; `docs/BACKUP.md`'s `symmemory.db` file name.
