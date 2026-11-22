# P6 — Brain joins the Desktop Cargo workspace

Status: implemented on branch `umbau/p6-workspace-join` (local commits). Spec: `plan.md` P6, `k2-workspace.md`,
`preserve-order-probe.md`. Gate evidence: `/Volumes/1TB_NVMe_SN850X/Dev/evidence/symaira/umbau-2026-11/p6/`.

## What changed

* Root `Cargo.toml`: `members` += `brain/rust/*` (20 crates; `brain/rust/test-support` is an include-only source
  directory and is excluded), `exclude = ["brain/browse", "brain/fuzz", "fuzz"]`, `[workspace.package] version =
  "0.16.1"` (only the Brain crates write `version.workspace = true`; every Desktop crate keeps `0.0.0`),
  `[workspace.dependencies]` union, release profile without `panic = "abort"` (D2: unwind; `lto`, `strip`,
  `codegen-units` kept). `brain/Cargo.toml` and `brain/Cargo.lock` are deleted; the root `Cargo.lock` holds both.
* `serde_json` keeps `preserve_order` (D1) and gains `raw_value`. Canaries that fail first and clearly if the feature
  is dropped: `brain/rust/symbrain-core/tests/serde_json_order.rs` (the feature is one workspace-wide setting, so one
  canary covers Desktop and Brain). A second canary in `symdesk-core` was dropped: `scripts/rust-port/frozen-contract.json`
  pins the passed-test count of `cargo test -p symdesk-core` (49), and `make port-contract` fails on 50.
* Dependency policy: one `deny.toml` (Desktop's package-scoped licence exceptions plus the `libfuzzer-sys` NCSA
  exception and the `RUSTSEC-2026-0543` chrono ignore with its reason), one `.cargo/audit.toml` (moved from
  `brain/.cargo/`).
* Release-profile panic test: `symbrain-mcp` gets a test-only binary `symbrain-panicmcp`
  (`required-features = ["test-panicmcp"]`) that runs the production `Server::serve_io` loop with a dispatcher that
  panics; `tests/release_panic_unwind.rs` expects JSON-RPC internal errors for a synchronous and a concurrent
  (`tools/call`) panic and a later answer from the same process. `make rust-release-panic-check` runs it with
  `cargo test --release`, so it uses the release profile; it is part of `make rust-gates`.
* `brain/Makefile`: target names unchanged, bodies select Brain's packages (`BRAIN_PKGS`, `-p` per crate) instead of
  `--workspace`, so Brain targets never build or test Desktop. `rust-audit`/`rust-deny`/audit+deny inside
  `rust-check` run from the repository root (that is where `deny.toml`, `.cargo/audit.toml` and `Cargo.lock` live).

## Decisions

* **Target directory of `make -C brain`.** One target per worktree for Desktop and Brain. The wrapper
  `brain/scripts/run-external-env.sh` now keeps an exported `CARGO_TARGET_DIR` (it must resolve under the NVMe) and
  otherwise derives its default from the **git top level**, not from `brain/`; `brain/Makefile`
  (`EXTERNAL_CARGO_TARGET_DIR`) mirrors that, and uses `../target` on CI. Cargo itself writes to
  `<root>/target` for a joined workspace, so `brain/target` no longer exists (`release.yml`/`release-candidate.yml`
  now package `target/release/symbrain`). No second full copy of the graph is built unless a caller sets a different
  `CARGO_TARGET_DIR` on purpose.
* **Lint tables.** No root `[workspace.lints]`: the Desktop and Brain crates keep their per-crate `[lints]`
  (Brain: `clippy::all`+`pedantic` = deny, `unsafe_code = deny`). `cargo clippy --workspace --all-targets
  --all-features -D warnings` accepts both.
* **Unsafe inventory.** `scripts/rust-port/unsafe-inventory.py` now includes `brain/rust/` (still excluded:
  `brain/browse/`, `brain/fuzz/`, `brain/migration/evidence/`, `brain/evidence/`). A crate root may deny
  `unsafe_code` through `[lints.rust]` in its manifest (Brain's convention) instead of a root attribute.
  Seven Brain test files hold 8 `unsafe` tokens (environment mutation, one `mkfifo`); each has an allowlist entry with
  its invariant and a focused test. `device_oracle_tests.rs` is an `#[ignore]`d oracle replay, so its entry is a
  documented invariant, not a running control (said in the entry).
* **Tests that assumed no `symdesk` beside `symbrain`.** In the joined target `target/debug/symdesk` sits next to
  `target/debug/symbrain`, and the gateway looks workers up beside itself first (P7). `desk_alias_native.rs` and
  `superseded_managed_copies.rs` (not sealed) now run the gateway from a private copy; behaviour under test is
  unchanged.
* **Release version contract.** `rust-version-contract` also builds with `SYMBRAIN_VERSION` and checks `symbrain` and
  `symguard version --json`. `scripts/release/set_version.py` reads the Brain version from the root
  `[workspace.package]`, the 19 internal pins (`path = "brain/rust/..."`) and the Brain entries of the root
  `Cargo.lock`; the group `brain`/`desktop` split is kept.

## Feature unification found by the join: `ureq/gzip`

`symdesk-ingest` enables `ureq`'s `gzip` feature; Brain's crates do not. Under the root workspace
(`cargo test --workspace`), Cargo unifies it into the one `ureq` that `symbrain-cli` links, so `ureq` inflates a gzip body
itself and strips `Content-Encoding`. Brain's sync client (`memory_cli/sync_net.rs`) expects the raw body and maps flate2's
errors; the frozen replay case `net_gzip_invalid` then saw `gzip decompression failed: invalid gzip header` instead of the
recorded `gzip: invalid header` (third difference in `memory_sync_replay`, next to the two kiri cases).
The client now maps ureq's decoder text to the feature-off text (`decoder_failure`), so the bytes are the same with the
feature on or off. Both modes are replayed by existing gates: `cargo test --workspace` (feature on) and
`make -C brain rust-check` (`-p <Brain crates>`, feature off; `cargo tree -p symbrain-cli -e features -i ureq` shows no
`gzip`). The shipped `symbrain` (`cargo build -p symbrain-cli`) is built feature-off, as before. `ureq` with the `gzip`
feature is not a Desktop behaviour change.

## Not touched

`testdata/port/**`, `crates/*/tests/data`, `brain/scripts/oracle-freeze/**`, `brain/migration/**`, every sealed
fixture. `brain/browse` keeps its own workspace, lock and `panic = "abort"`; `brain/fuzz` and `fuzz` keep their locks
(regenerated because their path dependencies now inherit the root `[workspace.dependencies]`; `brain/browse/fuzz`
has a stale lock on `main` already and was left alone).

## Follow-ups for the coordinator

* `AGENTS.md` (root) and `brain/AGENTS.md` still describe `brain/` as its own Cargo workspace ("Root Cargo workspace
  members", `Cargo.toml, Cargo.lock` in the tree, `make rust-check` "complete gate"). They are protected files and
  were not edited here.
* `brain/rust-toolchain.toml` duplicates the root pin (same channel; no `llvm-tools-preview`). Remove it when
  nobody runs `make -C brain coverage` against a fresh toolchain.
* Record/validation helpers under `brain/scripts/*-oracle/` that default to `brain/target/debug/symbrain` or hash
  `Cargo.toml`/`Cargo.lock` of `brain/` (`memory-cli-oracle`, `memory-historical-oracle`, `guard-standalone-oracle`,
  `guard-decide-oracle/native_repair.py`, `config-harness-oracle`) are ad-hoc oracle tooling, not part of any gate;
  they need `--rust`/`CARGO_TARGET_DIR` or a path update before their next use.

## Red on `main` before the join (not caused by P6, not fixed here)

* `symbrain-policy --test desk_universe_drift_tests desk_universe_matches_desktop_sources`: Desktop serves
  `import_paperless` (commits `6cf7f2ae8`..`ea88886f9`, 2026-11-19/20) but the P7 `DESK_TOOLS` universe and its
  sealed fixture `desk_universe.json` (group `desk-universe-oracle`) do not list it. Reproduced on `main`
  `729ded778` with its own Brain workspace (`evidence/.../p6/baseline-main-desk-universe.log`). A fix needs a new or
  re-sealed group (coordinator decision); a sealed test failing means the source/config is wrong, so it stays red.
* `symbrain-cli --test memory_sync_replay` cases `url_08`/`url_09` (brain#1090): a local `kiri` listener on `*:80`
  answers where the oracle expects "connection refused". Same on `main` (`p5/baseline/cargo-test.log`). The service
  is not stopped.

## Local runs

On macOS the Brain tests `symbrain-audit raw::tests::rejects_non_regular_targets_without_blocking` and the
`setup_source_layout` path need `SYMAIRA_EXTERNAL_RUNTIME_ROOT` (`make` at the root and `make -C brain` set it; a bare
`cargo test --workspace` does not).

## Gate status at the end of the P6 run (HEAD of this commit's parent `559ffe636` for all gates)

Red, both independent of the join:

* `cargo test --workspace --locked --no-fail-fast`: 2 failing binaries of 522, 3175 tests passed.
  `symbrain-policy --test desk_universe_drift_tests` (`import_paperless`, red on `main` 729ded778, see above) and
  `symbrain-cli --test memory_sync_replay` (`url_08`, `url_09` only: `kiri` answers on `*:80` with 404 where the oracle
  expects a refused connection; `curl http://127.0.0.1/` and `http://[::1]/` return 404 on this host; same two
  differences in `p5/baseline/cargo-test.log` on `main`). `make -C brain rust-check` stops at the same binary.
* Not run (disk floor, 12-16 GiB free, coordinator instruction): `rust-test` (nextest), `rust-version-contract`
  (release `--workspace` build), `rust-features`, `rust-coverage`, the doc-test stage of `make -C brain rust-check`.
  `release-build` (`cargo build --release --locked -p symdesk-cli -p symbrain-cli`) passed; the unset-version binaries
  report `symdesk devel` and `symbrain dev`, as on `main`.
