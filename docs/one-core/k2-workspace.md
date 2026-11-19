# K2 — One Cargo workspace

Status: design inventory (package I3). Base `8ef52ba83`. "Verified" = read in this tree or
reproduced by a command for this document (resolution experiments ran in scratch copies
under the Hermes scratch directory; **nothing was compiled, no lock in the repository
was touched**). Background: `evidence/symaira/umbau-2026-11/i2/repo-merge-inventory.md`
§H (re-verified below; two statements in it need correction, §2).

## 1. Recommendation (one paragraph)

Join `brain/rust/*` (20 crates) into the Desktop root workspace, **keep `brain/browse`
and both `fuzz/` workspaces separate**, but only after three things are settled in
earlier, separately verifiable packages: (1) `rusqlite`/`libsqlite3-sys` aligned on
`=0.41.1` (hard blocker, CoreKit pins it); (2) the `serde_json` decision: keep
`preserve_order` workspace-wide (Desktop's documented convention) and make the 52
non-alphabetical `json!` objects and the `Value` round-trips in Brain independent of the
feature, using Brain's own sealed fixtures as the detector; (3) release `panic` kept at
**unwind** for the joined workspace (Brain's MCP loop converts handler panics into
JSON-RPC errors, which `panic = "abort"` silently disables in production). The join
itself is then a mechanical commit (members, `[workspace.dependencies]` union, lock
merge) that both existing gate sets must pass unchanged. Verified by experiment: with
the rusqlite alignment the merged workspace resolves offline, adds 9 packages and moves
only `zeroize 1.9.0→1.9.1` on the Desktop side; the Brain side moves 36 crate versions
(§4), including `toml_edit 0.25.19→0.25.15` and `serde_json 1.0.151→1.0.154`, which need
fixture runs.

## 2. Today's two workspaces (re-verified)

| Item | Desktop root (`Cargo.toml`) | Brain root (`brain/Cargo.toml`) | `brain/browse/Cargo.toml` |
|---|---|---|---|
| members | 12 `crates/*` (:2) | 20 `rust/*` (:2-23) | 10 crates (:2) |
| resolver | `"3"` (:3) | `"2"` (:24) | `"3"` (:3) |
| edition / rust-version | 2024 / 1.98 (:6-7) | 2024 / 1.98 (workspace.package) | 2024 / 1.98 |
| `[workspace.package]` | no `version`; every crate `version = "0.0.0"` (e.g. `crates/symdesk-cli/Cargo.toml:3`) | `version = "0.16.1"`, crates inherit it | per-crate `=0.0.0` |
| toolchain file | `1.98.0`, `clippy`, `llvm-tools-preview`, `rustfmt` | `1.98.0`, `clippy`, `rustfmt` | `1.98.0` |
| `[profile.release]` | `codegen-units=1, lto="thin", panic="abort", strip=true` (:78-82) | **none** (unwind) | same as Desktop incl. `panic="abort"` (:57-61) |
| `[profile.dev.package.*]` | `symdesk-render opt-level=2`, `curve25519-dalek`/`ed25519-dalek opt-level=3` | none | none |
| lints | per-crate | `[lints.clippy] all+pedantic = deny`, `unsafe_code = deny` per crate | per-crate |
| cargo-deny / audit | `deny.toml` (exact licence exceptions per crate, `unmaintained="workspace"`) | `deny.toml` + `.cargo/audit.toml` (chrono RUSTSEC-2026-0543 ignore) | — |

Corrections to inventory §H: (a) `resolver = "2"` vs `"3"` is a non-issue here — both are
edition-2024 with `rust-version 1.98`; the merged-root experiment printed `Locking 9
packages to latest Rust 1.98 compatible versions` and no MSRV-driven surprise. (b) The
inventory says no `serde_json` feature in Brain differs except `preserve_order`; verified
(§3) — `arbitrary_precision` is enabled on **both** sides through CoreKit
(`symaira-core-{config,llm,mcp,version}` request `["arbitrary_precision","raw_value"]`,
shown by `cargo tree -e features -i serde_json`).

Brain also has `brain/fuzz` (`symbrain-mcp-fuzz`, depends on `../rust/symbrain-mcp`) and
Desktop has `fuzz/` (`symdesk-vault-fuzz`); both are nightly/cargo-fuzz workspaces with
their own locks (`cargo audit --file fuzz/Cargo.lock`, brain Makefile `rust-check`).
They stay separate.

## 3. `serde_json` and `preserve_order` (the central hazard)

### 3.1 What differs

Resolved feature sets (`cargo tree -e features -i serde_json --workspace`, both
workspaces): Brain `{arbitrary_precision, default, raw_value, std}`; Desktop adds
`{alloc, indexmap, preserve_order}`. `preserve_order` is declared once in the Desktop
root (`Cargo.toml:22-24`, comment: "preserve_order is workspace-wide so crate-isolated
and workspace builds serialize identically: write json! literals in the exact Go output
order"). Brain declares `serde_json = { version = "1.0.145", features = ["raw_value"] }`
(`brain/Cargo.toml:41`) and **no** brain manifest mentions `preserve_order`.

Meaning: without the feature `serde_json::Map` is a `BTreeMap` — keys are emitted
**sorted**; with it, `IndexMap` — **insertion order**.

### 3.2 Brain depends on the sorted behaviour (verified sample, not exhaustive)

* Go emitted `map[string]any` sorted. Brain's `json!({...})` objects therefore rely on
  `BTreeMap` to reproduce Go bytes whenever the literal is not written in alphabetical
  order. A scan of non-test `json!` literals (`scratch jsonorder.py`, brace-matching,
  objects with ≥2 keys): **70 objects, 52 not alphabetical** — `symbrain-memory/src/entity.rs`
  (9: `id,name,type,aliases,description,…` at :15-23), `symbrain-cli/src/health_probe.rs`
  (8), `symbrain-memory/src/consolidation_llm.rs` (7), `symbrain-gateway/src/embedded/skills.rs`
  (4), `symaira-cutover` (4), `symbrain-gateway/src/lib.rs:333-339`, …
* A sealed fixture proves the pattern: the gateway's `initialize` result is written
  `protocolVersion, capabilities, serverInfo, instructions` (`symbrain-gateway/src/lib.rs:333-339`)
  while `rust/symbrain-gateway/tests/fixtures/gateway_cases.json` (group `gateway-oracle`)
  pins `…"instructions":…,"protocolVersion":"2024-11-05","serverInfo":{…}` — sorted. Under
  `preserve_order` this response changes bytes and the sealed replay fails.
* `serde_json::Map`/`Value` round-trips (65 uses of `serde_json::Map`/`Map<String, Value>`
  outside tests; settings merge/write paths of `symbrain-harness`, `symbrain-skills`,
  `symbrain-cli`) would stop re-sorting user JSON. Whether each is Go-sorted or
  order-preserving needs a per-site read — **unverified; the probe in step K2-S0 produces
  the list mechanically.**
* `symaira-cutover` writes the on-disk pre-Rust backup manifest (`lib.rs:171,194,256`,
  `copy.rs:211`) from `json!` literals that are not sorted, and **`brain/browse` links the
  same crate by path** (`brain/browse/crates/symbrowse-cli/Cargo.toml:27`). After the join
  the crate would serialise with `preserve_order` when built from the root and sorted
  when built inside `browse` → the same source emits two byte layouts. Either the crate
  becomes order-independent (explicit field order via a struct / ordered writer), or
  `browse` is not allowed to share it. Recommended: make it order-independent in K2-S1.

### 3.3 Desktop depends on insertion order (verified)

Same scan on `crates/`: **109 objects, 55 not alphabetical** (e.g. `symroom-cli/src/mcp.rs`
initialize result, `symdesk-cli/src/{rules_cli,config_cli,ingest_cli,index_cli,mail_rules_cli}.rs`,
`symdesk-core/src/gofmt.rs`). Removing the feature breaks Desktop's frozen Go transcripts
in ~55 places. Direction therefore: **keep `preserve_order`, fix Brain**.

### 3.4 Feature scope is not per-crate

With `serde_json = { workspace = true }` in every Brain crate (19 `serde_json.workspace`
lines), each Brain crate inherits `preserve_order` regardless of which crates are built
together, so `cargo test -p symbrain-cli` and `cargo test --workspace` stay consistent
(the property Desktop's comment wants). The nested `brain/fuzz` and `brain/browse`
workspaces will **not** see it (own `serde_json`) — a canary test is cheap: add one
test in the joined workspace asserting `serde_json::to_string(&json!({"b":1,"a":2}))` is
`{"b":1,"a":2}`; if somebody drops the feature, every dependent fixture fails with one
clear message first.

### 3.5 Decision and detector

Decision (recommended default for Daniel, see `plan.md` D1): `preserve_order` **on**.
Detector: package K2-S0 is a throw-away branch that sets
`serde_json = { …, features = ["raw_value","preserve_order"] }` in `brain/Cargo.toml` only
and runs `make -C brain rust-check parity-smoke init-differential` with
`--no-fail-fast`. The failing-test list is the work list for K2-S1; **no sealed fixture
may be changed** (they are the Go oracle). Fix = reorder the source literal /
introduce a sorted writer, never re-seal.

## 4. Dependency-by-dependency impact (computed from both locks and a merged resolve)

`Cargo.lock`: Desktop 430 packages, Brain 268, browse 290. Shared names 237; identical
versions 201; **36 names differ** (below). Experiment: scratch copy with the Desktop
root manifest + 20 Brain members + `[workspace.dependencies]` union + Desktop's
`Cargo.lock` → offline resolution succeeded **only after** setting `rusqlite` to
`=0.41.1`; result: 458 packages, Desktop side changes **only** `zeroize 1.9.0→1.9.1`
(exact pin `=1.9.1` in `symbrain-memory/Cargo.toml`), new packages `filetime, hkdf,
libyaml-rs, signal-hook, tar, tempfile, toml_edit, yaml_serde` (+3 rusqlite wasm/hashlink
crates that stay in the lock only for the default features).

| Dependency | Desktop | Brain | Merged outcome / consequence |
|---|---|---|---|
| `rusqlite` / `libsqlite3-sys` | `=0.41.1` / 0.39.1 (`default-features=false`, `bundled`; `functions` only in `symdesk-ingest`) | `0.42.0` / 0.40.0 (`bundled, functions`; `hooks` in `symbrain-usage`; defaults on) | **cannot coexist** (`links="sqlite3"`; error reproduced). CoreKit `symaira-core-sqlite` pins `=0.41.1` at v0.23.0 and v0.23.1 → move Brain down (or wait for a CoreKit tag on 0.42 and move both). Both bundle SQLite **3.54.1**. Merged root needs `features=["bundled","functions"]` with defaults on for Brain; Desktop gains `hooks`, `wal`, `cache` features (harmless). Dependabot PR #1087 (→0.43) conflicts: close it in favour of a CoreKit-led bump |
| `serde_json` | `=1.0.154` + `preserve_order` | `1.0.145` caret, lock 1.0.151 | Brain moves to 1.0.154 and gains `alloc, indexmap, preserve_order` (§3) |
| `tokio` | `=1.53.3` no defaults + `io-util,macros,net,process,rt-multi-thread,signal,sync,time` | `symbrain-memory` `=1.53.3` + `rt-multi-thread,net,time,signal,sync,macros` (inline pin) | same version; Brain gains `process`, `io-util`. `browse` stays on `=1.54.1` (separate) |
| `toml` / `toml_edit` | `toml =1.1.5`; no `toml_edit` | `toml_edit 0.25.13` (lock 0.25.19); `toml` none | merged lock picks `toml_edit 0.25.15` (not 0.25.19) because Desktop's `toml_parser 1.1.3` is locked. Brain writes harness config TOML with it (`symbrain-harness`, `symbrain-skills/src/config_toml.rs`) → **run `skills-config-toml-oracle-check`**; pin `=0.25.19` and accept the `toml_*` bumps in Desktop if it differs |
| `serde`, `sha2`, `regex` | exact pins, `serde 1.0.229`, `sha2 0.11.1`, `regex =1.13.1` | carets, same locked versions | no change |
| `chrono` | absent | `0.4.45` `clock,serde,std` | new in Desktop's graph (deny.toml has a chrono advisory ignore on Brain's side only: merge `deny.toml` and `.cargo/audit.toml`) |
| `cap-std` | `=4.0.3`, `default-features=false` | `=4.0.3`, defaults (+ `cap-fs-ext`) | union = defaults on; `symbrain-instructions/Cargo.toml:12-13` has inline pins that should move to `[workspace.dependencies]` |
| `hyper`, `hyper-util`, `ring`, `bytes`, `hmac`, `zeroize` | `hyper =1.12.0`, `hyper-util =0.1.21` | same exact pins in `symbrain-memory` | identical; `hyper-util` gains `server,service`; `zeroize` moves +patch |
| CoreKit | six crates, tag `v0.23.0` (`Cargo.toml:13-18`), lock rev `a5b0c631b9…` | `symaira-core-llm` tag `v0.23.0` (`brain/Cargo.toml:49`) same rev | one pin; `browse` uses rev `d382b861…` for `symaira-core-version` (separate workspace, no conflict) |
| `rand`, `crc32fast`, `ureq-proto`, `rustls-*`, `wasm-bindgen*`, `windows-*`, `zlib-rs`, `ctutils` … | see list | see list | patch-level moves for Brain (36 names total) — no fixture-relevant behaviour expected, covered by running both gates |

Feature sets that change when merged (computed from `cargo metadata` of both original
workspaces vs the merged one): for Brain 27 packages gain features (notable: `serde_json`
`preserve_order`, `tokio` `process`, `ureq` `gzip`, `flate2` `zlib-rs`, `zip` deflate
variants, `hyper-util` `server`, `toml_datetime` `serde`, `chrono` `oldtime`) and
`rusqlite` loses `cache/hashlink/default` **if** the merged root keeps
`default-features = false` (it must not); for Desktop 9 packages gain features
(`rusqlite` `hooks, wal`, `chrono` `serde`, `rustix` `system`, `toml_*` `default`). None
of these is behavioural except `serde_json`; `ureq gzip` and `flate2 zlib-rs` change HTTP
decoding paths in Brain's usage clients (covered by `usage-oracle-check`).

## 5. Profile and panic decision

Brain's release builds today **unwind**. `symbrain-mcp/src/loop_helpers.rs:27-45`
(`dispatch_one`) wraps every dispatch in `catch_unwind` and answers `Internal error:
handler panicked`; test `dispatcher_panics_become_internal_errors_in_sync_and_concurrent_modes`
(`symbrain-mcp/tests/fixtures/gateway_protocol_tests_part2.rs:126`) pins it — but tests
run in the unwind dev profile, so a joined `panic = "abort"` release would pass every
test and still turn a handler panic into a dead gateway process in production. Desktop
has the mirror image: `symroom-cli/src/mcp.rs:1590` `catch_unwind` is dead code under
its own `panic = "abort"`. Recommendation (D2): joined root uses **`panic = "unwind"`
(drop the `panic` key)**; keep `codegen-units=1, lto="thin", strip=true`, keep the three
`[profile.dev.package.*]` overrides. Cost: unwinding tables in `symdesk`; benefit: both
catch sites become real. Add a release-profile process test that makes a Brain handler
panic and expects a JSON-RPC error (the missing test). `browse` keeps `panic="abort"`
(own workspace; its worker is a separate process).

`rust-version-contract` (`Makefile:1147-1153`) builds `--release --workspace` with
`SYMDESK_VERSION=0.12.2`; after the join it also builds `symbrain`/`symguard`.
Brain reads `SYMBRAIN_VERSION` through `option_env!` (`mcp_cli.rs:106`); the Makefile
must pass both variables and the version contract needs a Brain counterpart (today
`make -C brain build` does it, `brain/Makefile:54-56`).

## 6. Versions and members

Brain crates are `0.16.1` (inherit `workspace.package.version`), Desktop crates literal
`0.0.0` with `=0.0.0` path pins. A joined root keeps `[workspace.package] version =
"0.16.1"` **only for crates that inherit it**; Desktop crates keep their literal. Do not
unify versions in this package (the unified release tag/versioning is the release
package, `repo-merge-inventory.md` §E). Path pins between Brain crates are
`version = "0.16.1", path = "rust/…"` and must be rewritten to `brain/rust/…`.

## 7. CI and Makefile impact

* Desktop `make rust-gates` (`Makefile:1170`) = `rust-check rust-lint rust-test
  rust-features rust-coverage rust-security rust-unsafe-inventory rust-version-contract`,
  all `--workspace`: after the join they cover 20 more crates (clippy
  `-D warnings`, `cargo hack --each-feature`, nextest, llvm-cov). Brain crates carry
  `pedantic = deny` lints and `unsafe_code = deny`; Desktop's `rust-unsafe-inventory` must
  accept that. Budget the CI time (self-hosted macOS runner is offline per inventory §0).
* Brain `make rust-check` (`brain/Makefile:188-200`) runs `cargo … --workspace` from
  `brain/`; after the join `brain/` is no longer a workspace root, so the same commands
  must run with `-p`/`--manifest-path` or from the root (`EXTERNAL_RUN` wrapper).
  `parity-smoke`/`init-differential` call a built `symbrain`; keep `build-rust` targets
  and the target-dir variables valid. Keep **target names**, change only their bodies.
* Required checks (`lint`, `Rust`, inventory risk 3) must not be renamed; path-filtered
  jobs (`brain-ci.yml` "Brain changes") must still report.
* `Dockerfile:13-15` builds `-p symdesk-cli --bin symdesk --locked` from `COPY . .`; with
  a merged lock the `--locked` build still works but resolves a larger graph (cache
  invalidation only).
* `cargo-deny`: merge licence exceptions and the chrono advisory ignore into one
  `deny.toml`; move `.cargo/audit.toml` to the root `.cargo/`.
* `scripts/rust-port/frozen-contract.json` pins counts per `cargo test -p <crate> …`
  command; those commands stay valid after a join (package-scoped). `make port-contract`
  recomputes nothing from the workspace graph.
* Brain `scripts/oracle-freeze/registry.json` fixture paths are relative to `brain/`
  (`rust/symbrain-…/tests/fixtures/…`): the files do not move in a join, so the
  seals stay valid; `freeze.py` must keep resolving paths from `brain/` (inventory §C).

## 8. Does `browse` / `fuzz` join?

No. `browse` has different pins on purpose (`tokio =1.54.1`, `toml =1.2.1`, CoreKit rev
`d382b861…`, `reqwest`, `chromiumoxide`, `native-tls`), `panic="abort"`, and 290 crates
of browser tooling the main binaries do not link. Its one inbound edge is
`symaira-cutover` (§3.2). `fuzz/` workspaces must stay outside the lock of the product.

## 9. Sequence (each step gated by existing frozen checks)

| Step | Change | Gate (exact) | Fixtures |
|---|---|---|---|
| K2-S0 | throw-away probe branch: `preserve_order` in `brain/Cargo.toml` only; no merge | `make -C brain rust-check parity-smoke init-differential` run with `--no-fail-fast` → failing list recorded in `docs/one-core/preserve-order-probe.md` | none changed |
| K2-S1 | make Brain independent of the feature (reorder literals, sorted writers, `symaira-cutover` ordered output) — merged **before** the join, still in separate workspaces; green with the feature **off** | `make -C brain rust-check parity-smoke init-differential memory-oracle-check gateway-oracle-check` | none re-sealed |
| K2-S2 | align `rusqlite =0.41.1` in `brain/Cargo.toml` (shared with K1-P2) | same Brain gates + `cargo check -p symbrain-memory -p symbrain-usage` | none re-sealed (`db_oracle_tests.rs` error-code replays are the risk: unverified) |
| K2-S3 | join: root `members` + `[workspace.dependencies]` union; delete `brain/Cargo.toml`/`brain/Cargo.lock`; `exclude = ["brain/browse","brain/fuzz","fuzz"]`; pin `toml_edit =0.25.19`; `panic` key removed; canary test | `make port-contract`; `make rust-gates`; `make -C brain rust-check parity-smoke init-differential`; `cargo metadata --locked --offline`; `git diff --name-only <S2> HEAD -- brain/rust brain/scripts/oracle-freeze` lists **no fixture** | none |
| K2-S4 | dedupe: one `deny.toml`, one audit config, inline pins → workspace deps, CoreKit single pin | `make rust-security` + `make -C brain rust-audit rust-deny` | none |
| K2-S5 | CI/Makefile retarget (names kept), required-check smoke on a test PR | `actionlint`, `.github/tests` (brain `workflow-policy-check`), PR check list | none |

Everything in K2-S1 that touches a Brain `json!` literal is observable by an existing
sealed test; if a literal's order is **not** pinned by any fixture the change is
invisible and needs a new unsealed test only if it is a persisted/wire format.
