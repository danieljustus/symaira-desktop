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
  `~/.symaira/bin` (provenance `brain-source`), else the copy beside the running
  executable, else `PATH`, else any other managed copy. `symvault` and other
  children keep managed-then-`PATH`. No code path found `symdesk` through the
  manifest only; it had no lookup at all (the future `desk` alias uses this one).
- `symbrain doctor`: `superseded managed copies` section / `superseded_cores`
  JSON (only present when a leftover copy exists). `symbrain setup`: one stderr
  note per leftover copy. Neither deletes anything.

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
`setup_fix_mismatched_json` used to corrupt `symdesk`; it now starts from the
correct binaries (all skipped) because no managed core with a sealed counterpart
is left to mismatch. `scripts/test_rust_differential.py` (`RetiredCoresTests`)
checks the rewrite against both sealed transcripts.

Tests: `rust/symbrain-cli/tests/superseded_managed_copies.rs`,
`symbrain-managed/src/{manifest,superseded}.rs`, `symbrain-broker/src/locate.rs`,
`symbrain-cli/src/doctor_superseded.rs`.

## Drift check

`brain-manifest-drift.yml` / `scripts/manifest-drift-check.py` iterate the
manifest, so they now check `symvault` and `symcockpit` only; no code change,
comments updated. Nothing of ours is left to drift against.
