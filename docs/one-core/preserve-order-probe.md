# Brain `preserve_order` probe (P5 / K2-S0)

Status: **probe complete, fixes not yet made** (stopped at the disk-space floor, see §6).
Branch `umbau/p5-preserve-order`, base `main` = `6bbeee53f`. Scope: `brain/` only.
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
