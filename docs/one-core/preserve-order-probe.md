# Brain `preserve_order` probe (P5 / K2-S0)

Status: **complete** (P5). Brain output is byte-identical with and without `serde_json/preserve_order`; every
Brain gate is green in both modes except the host-interference case brain#1090 (see §10).
Branch `umbau/p5-preserve-order`. Scope: `brain/` only.
Evidence: `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/p5/` (`baseline/`, `probe/`).

Goal: Brain output must be byte-identical with and without `serde_json/preserve_order`,
because the Desktop workspace enables the feature (decision D1) and P6 compiles Brain
crates with it. Without the feature `serde_json::Map` is a `BTreeMap` (keys sorted);
with it, an `IndexMap` (insertion order). Fix = source, never a sealed fixture.

## 1. Probe setup

* `brain/Cargo.toml` `[workspace.dependencies] serde_json`: `features = ["raw_value"]` →
  `["raw_value", "preserve_order"]`.
* `--locked` fails after that edit (`cannot update the lock file`). `cargo metadata
  --offline` (no `--locked`) rewrites `brain/Cargo.lock` with **exactly one added line**
  and no version change: in `[[package]] serde_json 1.0.151` `dependencies`, `"indexmap",`
  (indexmap 2.14.2 was already in the lock). Patch: `probe/probe-flag.patch`.
* Consequence for the branch: a lock that contains the `indexmap` edge is not accepted by
  `--locked` while the feature is off (cargo wants to drop the edge). The flag and the lock
  line must change together; P6 re-resolves the joined lock anyway.
* `serde_json` already resolves with `arbitrary_precision` (via `symaira-core-llm`) in
  both modes; only `preserve_order`/`indexmap` differ.

## 2. Baseline (feature off, `main`)

`cargo test --workspace --all-features --locked --no-fail-fast`: 202 test binaries,
1888 passed, **1 failed**, exit 101 (`baseline/cargo-test.log`).

* `symbrain-cli --test memory_sync_replay frozen_go_observations_replay_natively`:
  cases `url_08` (`http://[::1]:`) and `url_09` (`http://127.0.0.1:/`) expect "connection
  refused" on port 80 and get `remote returned status 404`. Cause: a local listener
  `kiri` (PID 62351, `*:80` IPv4+IPv6, `lsof -nP -iTCP:80 -sTCP:LISTEN`) answers. This is
  brain#1090, host interference, unrelated to ordering. Not stopped, not hidden.

`make -C brain <target>` (each run separately; `baseline/gates/summary.txt`):
`rust-check` rc=2 (stops at the kiri test above, before doc tests/audit/deny),
`parity-smoke` 0 (878 cases), `init-differential` 0 (20/20), `memory-oracle-check` 0,
`gateway-oracle-check` 0, `mcp-oracle-check` 0, `cli-oracle-check` 0,
`oracle-freeze-check` 0, `lint` 0.

## 3. Probe result (feature on)

`cargo test --workspace --all-features --locked --no-fail-fast` (`probe/run1/`): 1882 passed,
**7 failed in 7 binaries**, rc=101. One is the baseline kiri failure; **6 are new**.
`parity-smoke`, `init-differential`, `memory-oracle-check`, `gateway-oracle-check`,
`mcp-oracle-check`, `cli-oracle-check`, `oracle-freeze-check` all rc=0 with the feature on
(`probe/run1-gates/summary.txt`; the fixture-hash checks do not execute code, and
`parity-smoke`/`init-differential` replay no path whose key order differs).

| # | Failing test (binary) | Site | Classification | Fix |
|---|---|---|---|---|
| 1 | `full_route_matrix_side_effects_and_shutdown_match_the_oracle` (`symbrain-cli/memory_serve_oracle`), 7 observations: `status`, `status-post`, `status-after-search`, `revoke-token`, `revoke-jti`, `host-localhost`, `host-ipv6` | `symbrain-memory/src/http/routes.rs:150` (`/api/status` `json!`: status,version,server,embedding_backend) and `http/write.rs:266` (`revoke`: status,jti) | Go sorted `map[string]any`; Rust literal not alphabetical | reorder literals alphabetically (`embedding_backend,server,status,version` / `jti,status`) |
| 2 | `fixture_is_the_complete_gateway_black_box_contract` case `initialize-capabilities` (`symbrain-gateway/gateway_tests`) | `symbrain-gateway/src/lib.rs:334` `initialize_result` | Go sorted map | alphabetical literal: `capabilities,instructions,protocolVersion,serverInfo` |
| 3 | `loop_dispatches_requests_and_keeps_transport_mode_symmetric` (`symbrain-mcp/gateway_protocol_tests`) | the unsorted `json!` literal is in the **sealed** test file `tests/fixtures/gateway_protocol_tests_part1.rs` (registered in the oracle registry; must not change). Real site: `Response` serialisation in `symbrain-mcp/src/model.rs` (`id`/`result`/`error.data` are `Value`) | Go sorted map, delivered through a `Value` | sort object keys when `Response` is serialised (`serialize_with` that emits sorted keys, recursive); this also covers every dynamic `Value` a handler builds or a child returns |
| 4 | `all_variant_targets_match_go_golden_trees` (`symbrain-skills/render_materialize_tests`): `.symskills.json` drift (`output_digest`/`sha256` of `SKILL.md` differ, same sizes) | `symbrain-skills/src/encode.rs` `Metadata::serialize` iterates `serde_json::Map` in insertion order into the YAML frontmatter | Go yaml marshals `map` sorted | iterate keys sorted (recursive) |
| 5 | `yaml_dependency_preserves_scalar_types_and_rendered_documents` (`symbrain-skills/yaml_dependency_compatibility`) | same `encode.rs` `Metadata` (actual `metadata:` order `quoted,integer,float,boolean,absent,maximum,nested`, expected sorted) | Go sorted map | same fix as #4 |
| 6 | `go_install_status_fixture_matches_rust_statuses_and_artifacts`, case `fresh_copy_custom_base` (`symbrain-skills/install_oracle_tests`) | not isolated yet; candidates: `SKILL.md` frontmatter metadata (same `encode.rs` cause) and `install/uninstall.rs:177` marker literal (`schema_version,target,name,removed_at`) | Go sorted map | re-run after #4; reorder the `uninstall.rs` literal alphabetically (`name,removed_at,schema_version,target`) |
| – | `frozen_go_observations_replay_natively` (`symbrain-cli/memory_sync_replay`) | url_08/url_09 only (compares parsed JSON; the printed `got` shows insertion order but no ordering difference is reported) | host interference (kiri :80), also fails in the baseline | none |

Each failing test panics at its first difference, so a binary may hide further sites;
re-run the probe after the fixes until zero ordering failures remain.

## 4. Sites the tests did not execute (static scan, per-site reading still required)

`probe/static-scan-nonalpha-json-literals.txt` (`scratch jsonorder.py`, non-test `json!`
objects with ≥2 keys: **58 objects, 45 not byte-alphabetical**). Besides #1–#6, the notable
ones are: `symbrain-memory/src/entity.rs` (9 objects, entities/query-log/graph output),
`entity_api.rs`, `consolidation_llm.rs`/`conflict_llm.rs` (JSON schemas sent to an LLM),
`activity_stage.rs`, `sync_lifecycle.rs`, `symbrain-gateway/src/embedded/{skills,skills_status}.rs`,
`symbrain-cli/src/{health_probe,skills_cli/pull}.rs`, `symbrain-skills/src/install/uninstall.rs`,
`symbrain-broker/src/bin/fakemcp.rs` (test double), and **`symaira-cutover/src/lib.rs:171,194,256`**
(on-disk backup manifest; `brain/browse` links this crate by path, so it must be
order-independent explicitly: alphabetical literals give identical bytes in both modes and
in `browse`'s non-`preserve_order` build).

Dynamic `serde_json::Map` writers that need a per-site read (insertion order vs. sorted
in Go): `symbrain-gateway/src/embedded/skills_tools.rs:223`, `symbrain-cli/src/doctor_core.rs:281`,
`symbrain-gateway/src/dispatch.rs:34`, `symbrain-broker/src/client.rs:415,489`,
`symbrain-audit/src/redact.rs:99,167` (audit log lines), `symbrain-guard-core/src/sequence.rs:341`
(canonicalisation, already explicit), `symbrain-memory/src/{entity.rs:114,store.rs:400,
list_rows.rs,search_rows.rs,consolidation.rs}` (memory `metadata` maps, from user JSON),
and the settings writers in `symbrain-harness` (`json.rs`, `go_json.rs`, `json_parser.rs`)
and `symbrain-skills` (`marker.rs` `extra: BTreeMap<String, Value>`, whose nested `Value`s
still re-serialise in source order under the feature). Unverified count; nothing here is
claimed safe until read.

## 5. Plan for the fixes (not done)

1. `symbrain-core`: small `json_order` helper (sorted serialisation of `Value`, deep).
2. Apply to `Response`/`ErrorObject` (#3), `encode.rs` (#4/#5), and the memory/skills/CLI
   writers found by the reading in §4 (sorted where Go sorted; keep source order only where
   Go passed raw JSON through, e.g. harness settings files that must keep user key order
   in both modes — decide per site and record it here).
3. Reorder every non-alphabetical `json!` literal in §4; add `scripts/check-json-key-order.py`
   (the scan used here) as a `make json-order-check` gate so literals cannot regress.
4. Keep `preserve_order` **off** in `brain/Cargo.toml` on this branch (flag + lock line
   would force a lock that `--locked` rejects with the feature off). Add
   `make preserve-order-check`: backs up `Cargo.toml`/`Cargo.lock`, enables the flag,
   regenerates the lock with `cargo metadata --offline`, runs `cargo test --workspace
   --all-features --locked --no-fail-fast`, `parity-smoke`, `init-differential`, and
   restores both files (trap). Both modes then stay green until P6 flips the flag.

## 6. Why this stops here

The shared volume dropped from 26 GiB to ~6 GiB free during the two cold Brain builds
(this worktree's own target `cargo-target/71d39f0bca6ea9b3` is 12 GB) plus other cargo
jobs; the P5 rule is to stop below 10 GiB. No source file was changed after the probe, so
the tree is at `main` + this document. Nothing was deleted.


## 7. Fixes made (P5 step 3)

Rule applied: the invariant is *feature-off bytes* (the sealed oracles pass there), i.e. every `Value`/`Map`
that Go emitted as a sorted `map[string]any` is sorted at its serialisation boundary; struct field order and
raw passthrough (`RawValue`, bytes copied from a file) are untouched. `serde_json::to_value(struct)` and
`json!({.. struct ..})` also sort nested struct fields when the feature is off, so those boundaries need the
same explicit sort. Helper: `symbrain-core::json_order` (`SortedValue`/`SortedMap`, `serialize_sorted*`
serde_with helpers, `sorted(Value)`, `to_string_sorted`, `map_to_string_sorted`, `to_string_pretty_sorted`).

| # | Failure (feature on, run1) | Fix | Red | Green |
|---|---|---|---|---|
| 1 | `memory_serve_oracle` (7 observations) | alphabetical literals in `routes.rs` (`/api/status`) and `write.rs` (`revoke`) | probe/run1 | fix-on-cargo-test-run3.log |
| 2 | `gateway_tests` `initialize-capabilities` | alphabetical `initialize_result` literal | probe/run1 | run3 |
| 3 | `symbrain-mcp/gateway_protocol_tests` (sealed fixture) | `Response`/`ErrorObject`/`GatewayResponse` serialise `id`/`result`/`data` sorted | probe/run1; canary `fix-red-mcp.log` | run3 |
| 4 | `render_materialize_tests` `.symskills.json` digest | `encode.rs` `Metadata` iterates keys sorted | probe/run1; canary `fix-red-skills-encode.log` | run3 |
| 5 | `yaml_dependency_compatibility` | same as 4 | probe/run1 | run3 |
| 6 | `install_oracle_tests` `fresh_copy_custom_base` | **not a production defect**: the marker bytes keep struct order in both modes; the unregistered test's *normaliser* decoded to `Value` and relied on it being sorted. Normaliser now sorts explicitly. `uninstall.rs` tombstone literal also made alphabetical | `fix-on-cargo-test-run2-3failures.log` | run3 |
| 7 (new, run2) | `gateway_tests` `tools-list-catalog` | broker re-encodes the child's reply (`Value`) with `to_string_sorted` (Go decoded into `map[string]any`); the unregistered test's child-schema normaliser sorts explicitly | `fix-on-cargo-test-run2-3failures.log` | `fix-on-gateway-tests-rerun.log` |
| – | `memory_sync_replay` url_08/url_09 | none: brain#1090 (kiri on :80, PID 62351; not stopped) | baseline | same 2 differences |

Registered/sealed files were not touched (`registry.json` / `manifest.json`: only `tests/fixtures/**` and four
listed `.rs` files; `install_oracle_tests.rs` and `gateway_tests.rs` are not registered).

## 8. Per-site decisions for §4 (one line each)

* `symaira-cutover` (171/194/256, `copy.rs` entries): sorted recursively in `write_atomic` (the crate has no
  `symbrain-core` dependency and `browse` builds it without the feature); canary `tests_order.rs`.
  Note: `-p symaira-cutover` alone does not unify the feature; the canary is red only with `-p symbrain-core`
  alongside or in the workspace run (`fix-red-cutover*.log`).
* `memory/entity.rs`, `entity_api.rs` (entities, query-log, relate, graph, entity row): Go `map[string]any`, `Value`s
  built by literals/maps and returned to serialisers: `sorted()` at return. Canary `symbrain-memory/tests/key_order.rs`.
* `memory` `Memory.metadata` (derive Serialize), `write.rs` stored metadata, `search_rows.rs`, `list_rows.rs`,
  `gojson::render_value`: Go `map[string]string` sorts; sorted at each boundary. `consolidation_apply.rs`,
  importers: `BTreeMap<String,String>`, no change. `sync_graph.rs` aliases: `serialize_with`; `sync_graph_apply.rs`:
  sorted text; `cli/memory_cli/sync_graph.rs` relay payload (struct inside `json!`): sorted.
* `consolidation_llm.rs`/`conflict_llm.rs` schemas (sent to the LLM): `sorted()`. `activity_stage.rs`,
  `sync_lifecycle.rs` literals (stored in the DB): alphabetical.
* `gateway/embedded/skills.rs`, `skills_status.rs`, `memory.rs` (`json!` containing `Memory`): `pretty(&SortedValue(..))`.
* `gateway/embedded/skills_tools.rs:223`: argument decoding map, only looked up, never serialised: no change.
* `gateway/dispatch.rs` `handle_call`: the decoded `arguments` of every routed call were re-encoded with
  `Value::to_string`; now `to_string_sorted` (review C2, test `dispatch_key_order`). `routing.rs`
  `inject_identity`: the injected-identity branch re-encodes with `map_to_string_sorted` (review C1, test
  `identity_key_order`); the raw branches forward the already sorted bytes unchanged.
* `broker/client.rs` requests (`SortedMap`) and result re-encode (`to_string_sorted`); `fakemcp.rs` writes sorted
  (Go test double was a map); `cli/health_probe.rs` request bodies and SSE re-encode: sorted.
* `cli/doctor_core.rs:281`: map copied into a `BTreeMap`, values only read: no change.
  `harness/server_info.rs`: `from_fields` already sorts `env_names` (canary was green while red: dropped).
* `harness/json.rs`, `go_json.rs`, `json_parser.rs`: own `Object` type (ordered key vector + `HashMap`), not
  `serde_json::Map`; settings files keep the user's key order in both modes: no change.
* `skills/install/marker.rs` `extra` (flatten): `serialize_with` sorted nested values (canary
  `key_order_independence.rs`); `materialize_manifest.rs` marker values: sorted pretty; `pull.rs` `from`/`to`:
  sorted; `skills_cli/pull.rs` literal: alphabetical.
* `audit/redact.rs`: already explicit (keys sorted, `go_format` sorts objects): no change.
  `guard-core/sequence.rs`: `canonical_value` already explicit; `model.rs` `ToolCall.args/result`: `serialize_with`
  (Go `any` payload sorted); `usage/provider_quota.rs` request literal (missed by the first scan): alphabetical.
* `mcp/raw_skills.rs`, `frame.rs`: input decoding / test only.

## 9. Earlier hand-over (superseded by §10)

The first worker stopped at the disk floor after the feature-on run; §10 holds the final results.

## 10. Final results (P5 complete)

Evidence: `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/p5/fin-*` (footprint-only env
`CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0`, brain's own wrapper target). Committed mode = feature **off**;
feature **on** = `probe/probe-flag.patch` applied in the working tree only (never committed, reverted afterwards).

| Gate | off (committed) | on (probe patch) |
|---|---|---|
| `make lint` (fmt + clippy `-D warnings`) | 0 (`fin-off-gates2/lint.log`) | 0 (`fin-on-gates2/lint.log`) |
| `cargo test --workspace --all-features --locked --no-fail-fast` | 101: 241 binaries, 1903 passed, **1 failed** (`fin-off-cargo-test.log`) | 101: 241 binaries, 1904 passed, **1 failed** (`fin-on-cargo-test.log`) |
| `rust-check` | 2 at the test stage (`fin-off-gates/rust-check.log`); stages before it (replay checks, fmt, check, clippy) passed | not run as one target (its test stage is the row above) |
| `rust-check` stages after the test stage, run by hand | doc tests 0, `cargo audit` 0, `cargo deny check` 0, fuzz audit 0, fuzz deny 0 (`fin-off-rc-*.log`) | doc tests 0, audit 0, deny 0 (`fin-on-rc-*.log`) |
| `parity-smoke` | 0 | 0 |
| `init-differential` | 0 | 0 |
| `memory-oracle-check`, `gateway-oracle-check`, `mcp-oracle-check`, `cli-oracle-check` | 0 each | 0 each |
| `oracle-freeze-check`, `skills-config-toml-oracle-check`, `usage-oracle-check`, `broker-oracle-check` | 0 each | 0 each |

Logs: `fin-off-gates/<target>.log`, `fin-on-gates/<target>.log`, summaries in `summary.txt` beside them.

The only failing test binary in both modes is `symbrain-cli --test memory_sync_replay`
(`frozen_go_observations_replay_natively`, cases `url_08`/`url_09`): brain#1090, the local `kiri` listener on `*:80`
(PID 62351) answers where the oracle expects "connection refused" (404 instead). It fails identically on `main`
(`baseline/cargo-test.log`); the service was not stopped. The test-name sets of the off and on runs are identical.

Canary for the broker (`symbrain-broker/tests/key_order.rs`; `fakemcp` gained `FAKEMCP_RAW_REPLY` so the child can
reply in `Value` order): request path (`SortedMap`, child echoes the arguments it parsed) and result path
(`to_string_sorted`, `tools/list` `inputSchema`). Red with the feature on when the two `client.rs` hunks are reverted
in scratch (`fin-canary-broker-on-red.log`, both tests fail with insertion-order output), green with the fix on
(`fin-canary-broker-on-green2.log`) and off (`fin-canary-broker-off-green.log`). Each hunk was reverted together; the
two tests touch disjoint paths.

Lock: `brain/Cargo.lock` differs from `main` by exactly one line, `symbrain-core` in the `symbrain-broker`
dependencies. It is required (`client.rs`, `fakemcp.rs` use `symbrain_core::json_order`; `symbrain-core` has no
dependency on `symbrain-broker`, so no cycle). `cargo metadata --locked --offline` passes in the committed mode
(`fin-off-metadata-locked.log`) and with the probe patch (`fin-on-metadata-locked.log`).

Residuals: `scripts/check-json-key-order.py` / `make preserve-order-check` (§5.3/§5.4) were not added; the scan is
`evidence/.../p5/jsonorder2.py`. P6 flips the flag and re-resolves the joined lock. Dynamic `Value`s that Go passed
through unsorted are kept in source order by design (§8).
