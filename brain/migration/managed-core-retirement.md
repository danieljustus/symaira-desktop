# Managed-core retirement: `symdesk` and `symbrowse` (R4)

PB-2026-09-09 rev. 8 §10: Desktop, Brain, Browse, Operate and Scope ship from one
repository and one tag. `symdesk` (Desktop archive) and `symbrowse` (Brain
archive) therefore stop being foreign cores that `symbrain setup` downloads.
Refs #1079 (pin one release behind), #1080 (`~/.symaira/bin` duplicates Homebrew
binaries in outdated versions).

## What changed

- `rust/symbrain-managed/assets/manifest.json` lists only `symvault` and
  `symcockpit` (separate products).
- `rust/symbrain-managed/assets/superseded-cores.json` is the reviewed table of
  the two retired cores (`symdesk` ships with the Desktop archive, `symbrowse`
  with the Brain archive). `symbrain doctor`, `symbrain setup` and the replay
  script read it.
- Lookup (`symbrain-broker/src/locate.rs`): `symbrowse`, `symoperate`,
  `symscope` and `symdesk` resolve to a `setup --from-source` build in
  `~/.symaira/bin` (provenance `brain-source`, checked by the one shared
  `symbrain_managed::is_verified_source_build` that doctor uses too: regular
  files only, `binary_sha256` must match the binary), else the copy beside the
  running executable, else `PATH` (empty and relative entries skipped), else any
  other managed copy. `symvault` and other
  children keep managed-then-`PATH`. No code path found `symdesk` through the
  manifest only; it had no lookup at all (the future `desk` alias uses this one).
- `symbrain doctor`: `superseded managed copies` section / `superseded_cores`
  JSON (only present when a leftover copy exists; a leftover `symbrowse` is
  listed there only, not again in `managed_modules`; `provenance_stale` flags a
  source-build sidecar that no longer matches its binary). `symbrain setup` and
  `symbrain doctor --fix`: one stderr note per leftover copy. `setup` says a
  configured worker "was not found beside symbrain" only when no shipped copy
  exists at all (neither beside `symbrain` nor on `PATH`). None of them deletes
  anything.

Trust boundary of the `--from-source` preference: the sidecar hash catches a
binary that was swapped or corrupted without its sidecar, but binary and sidecar
both live in the user's own `~/.symaira/bin`, so any process running as that user
can rewrite them together and win over the shipped copy; same-user code execution
is outside what this tool defends against.

## Existing user after the upgrade

`~/.symaira/bin/{symdesk,symbrowse}` and their `.provenance.json` stay on disk.
`symbrain setup`/`doctor --fix` neither update nor remove them; the shipped copy
(beside `symbrain`, or on `PATH` via Homebrew) wins at run time. `doctor` shows
the winner and `rm -f <copy> <copy>.provenance.json`; when no shipped copy exists
it keeps the managed one and names `brew install danieljustus/tap/<formula>`.
There is no published release between this change and the unified release
pipeline (R2b), so no user sees an intermediate state.

## Frozen fixtures: nothing re-sealed

The Go recordings that mention the retired cores are history and stay
byte-identical (`oracle-freeze-check`: unchanged):

| Fixture (group) | Pins | Handling |
| --- | --- | --- |
| `rust/symbrain-cli/tests/fixtures/managed_manifest.json` (`managed-manifest-testdata`) | Go-era manifest, 4 cores | untouched; only read by `scripts/rust-differential.py` for pin mapping (retired cores have no shipped counterpart and are skipped) |
| `rust/symbrain-managed/tests/fixtures/oracle_expectations.json` (`managed-oracle`) | core naming/asset cases | untouched; the cases carry their own core definitions, not the asset. `oracle_differential_tests.rs` expects `sealed core set - superseded-cores.json` |
| `rust_differential_go.{darwin,linux}.json` (`rust-differential-*`) | 24 cases print the 4-core doctor table or the setup report | untouched; replay removes exactly the retired cores' entries |

A re-record would need the retired Go toolchain and a manifest edit in Go
sources that no longer exist, so the declared-removal rule applies (same pattern
as `cli-additions.md`): every core is processed independently and printed sorted,
so the Rust output equals the sealed output minus the retired cores' entries.
`scripts/rust-differential.py` (`with_retired_cores`, `without_retired_files`)
applies that removal to the sealed stdout, stderr and file listing; a full replay
fails unless exactly the 24 cases in `RETIRED_CORE_CASES` were rewritten.
`setup_fix_mismatched_json` used to corrupt `symdesk`. The case name is the key
into the sealed transcripts and cannot change, so the case keeps it; its setup
function is now `setup_correct_binaries_for_retired_symdesk_mismatch` and starts
from the correct binaries (replayed as all skipped). Corrupting a still-managed
core (`symvault`, `symcockpit`) instead would print a repair line the sealed
bytes do not contain, which only a re-seal could reconcile. Repair of a
mismatched core is covered natively by `setup_repair_native` and
`doctor_fix_native`, not by this replay case. `scripts/test_rust_differential.py` (`RetiredCoresTests`)
checks the rewrite against both sealed transcripts.

Tests: `rust/symbrain-cli/tests/superseded_managed_copies.rs`,
`symbrain-managed/src/{manifest,superseded}.rs`, `symbrain-broker/src/locate.rs`,
`symbrain-cli/src/doctor_superseded.rs`.

## Drift check

`brain-manifest-drift.yml` / `scripts/manifest-drift-check.py` iterate the
manifest, so they now check `symvault` and `symcockpit` only; no code change,
comments updated. Nothing of ours is left to drift against.
