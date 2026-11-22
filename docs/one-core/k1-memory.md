# K1 — Desktop uses the memory library instead of a process

Status: design inventory (package I3, read-only), now implemented: P3 added the opt-in embedded port, **P4
(2026-11-21) flipped the default** (§11.0). Closes the design question behind
desktop#1403 ("Memory integration still shells out to the retired symmemory binary").
Base: `8ef52ba83`, branch `umbau/i3-core-seams`. Paths are relative to the repository
root. "Verified" means read in this tree or produced by a command run for this
document; "unverified" means inferred and still needs a spike. Contract:
`docs/product-boundaries.md` §10 step 4 ("memory access from Desktop").

## 1. Recommendation (one paragraph)

Link `brain/rust/symbrain-memory` into `symdesk-service` as a **second, opt-in
implementation of the existing memory port** and keep the process adapter
byte-for-byte as it is, because 30 compose calls, the 41-case ingest/meeting process fixture (3 cases drive
the fake tool), the doctor fixtures and the MCP descriptions are frozen against it. Three prerequisites, in order:
(1) additive entity API in the memory crate (`ensure_entity`, `entity_by_name`, a
name-resolving `relate`, a public DB-path resolver) — today's `Store::relate` is unsafe
on existing data; (2) align `rusqlite` to `=0.41.1` in the Brain workspace (CoreKit
`symaira-core-sqlite` pins `=0.41.1` and Desktop cannot move first); (3) add
`exclude = ["brain"]` to the Desktop root manifest. Option (c), a subprocess to
`symbrain memory`, is **not** viable as an interim: that CLI has no `entity` command and
its `set` has a different grammar. Flip the default to embedded only in the last package,
with the test harness pinned to the process backend so no frozen fixture byte changes.

## 2. Every call site that reaches memory (verified)

### 2.1 Rust, Desktop

| Site | What it does | Memory operations needed |
|---|---|---|
| `crates/symdesk-service/src/memory.rs` (whole file, 363 lines) | The only exec site: `run_tool` (:63-79) and `run_symmemory` (:236-259) `Command::new(resolve("symmemory"))` with 5/10/15 s deadlines (:121, :144, :270, :300, :320, :344) | `entity list --output json` (:118-134), `entity neighbors <name> --output json` (:141-191), `entity show <name> --output json` (first JSON value only, :267-281), `entity add <name> --type <t>` (:289-305), `entity relate <from> <rel> <to>` (:312-324), `set --value <v> --scope <s> --output json [--entities a,b]` (:331-363) |
| `crates/symdesk-cli/src/meeting_cli.rs:1110-1120` | `symmemory()` gate: `ToolCache::has_tool(&resolver,"symmemory")`, else error `symmemory not found on PATH` (const :27) | availability only |
| `meeting_cli.rs:1122-1158` (`meeting participant candidates`) | `memory::resolve_candidates` | `entity list` (exact name, then alias, case-insensitive; empty label never reaches the tool, memory.rs:199-233) |
| `meeting_cli.rs:1161-1187` (`participant create`) | `memory::ensure_entity(name,"person")` (:1174) | `entity show`, `entity add --type person`, `entity show` |
| `meeting_cli.rs:1204-1300` (`meeting publish`) | `ensure_entity(meeting_name,"other")` (:1219), `list_entities` (:1228), `relate_entities(name,"attended",meeting)` (:1246), `set_memory(value,"project",[meeting_name])` (:1279) | show/add, list, relate, set |
| `crates/symdesk-cli/src/related_cli.rs:98-175` (`symdesk related`) | gate `has_tool("symmemory")` (:102) → empty result when absent; `list_entities` (:108), `get_neighbors(entity.name)` (:149) | list, neighbors |
| `crates/symdesk-cli/src/mcp/service_tools.rs:29,91-98` | MCP tool `desk_related` calls `related_cli::related` — the only MCP tool that reaches memory (read-only and read-write catalog both list it) | list, neighbors |
| `crates/symdesk-cli/src/doctor_cli.rs:28-30` | `SIBLING_TOOLS = [symmemory, symvault, symbrowse]`, install hint `brew install danieljustus/tap/symmemory` | PATH probe (`version --json`, 1 s: `crates/symdesk-core/src/compose_probe.rs:32-80`) |
| `crates/symdesk-contacts/src/memorylink.rs` (+ migration `0006_memory_links.sql`) | Stores a reviewed `MemoryEntityID` per contact; "never talks to SymMemory itself" (:1-3) | none (id column only; id scheme matters, see §5.3) |

No other Rust crate execs `symmemory` (`git grep -i symmemory -- crates` is exhaustive for
the sites above; `symdesk-ingest` `list_entities` is the unrelated Paperless client,
`paperless.rs:295-306`). `symdesk serve` does not call memory (no hit in
`crates/symdesk-protocol`, `crates/symdesk-cli/src/serve_cli.rs`).

### 2.2 Swift app (no direct memory access)

The app never opens a DB or runs `symmemory`; it shells to the CLI and reads the doctor
report: `Sources/SymDeskCore/DeskCore.swift:1527` (`meeting participant candidates`),
`:1551` (`meeting publish`); `Sources/SymDeskCore/DeskCoreModels.swift:143` (managed tool
`symmemory` with tap `danieljustus/tap/symmemory`) and `:148-162` (`ToolAvailability`);
`Sources/SymDeskApp/UI/DiscoverView.swift:410-418` (card "SymMemory (RAG/Graph)", link to
the archived `symaira-memory` repository); `DoctorReportPopoverView.swift:29`;
`Tests/SymDeskCoreTests/DeskCoreTests.swift:287-332` (doctor JSON with
`tools.symmemory`), `Tests/SymDeskAppTests/MeetingReviewModelTests.swift:580-583`.
**Consequence:** switching the Rust CLI to an embedded store needs no Swift change except
the Discover/doctor presentation; the Swift tests pin the doctor JSON shape.

### 2.3 internal/compose PATH probes

The Go-named compose layer lives in `crates/symdesk-core/src/compose.rs` (resolver:
`SYMAIRA_BIN`, managed runtime, `PATH`; `from_environment` :60) and
`compose_probe.rs` (`ToolCache`, `probe`). The probe is "read-only version probing with a
one-second deadline" and applies to `symmemory`, `symvault`, `symbrowse` only; `docs/PLAN.md:21`
states the PATH probe "now only holds for `symmemory`" (everything else was absorbed
in-process).

### 2.4 Docs that name the old binary (not code)

`README.md:21`, `BACKUP.md:14,163`, `docs/BACKUP.md:65-87` (default path
`~/.local/share/symmemory/symmemory.db` — the current Brain store file is `default.db`,
see §5.1; **doc discrepancy, unverified which name the archived Go runtime used**),
`VAULT.md:203-209` (publish semantics, PII redaction "inside symmemory"),
`docs/PLAN.md:44,133`.

## 3. Frozen Desktop fixtures that pin the process behaviour (verified)

| Fixture | Replay test (replay count from `scripts/rust-port/frozen-contract.json`) | What is pinned |
|---|---|---|
| `testdata/port/ai/compose-memory.json` (30 calls: `assert_eq!(fixture.calls.len(), 30)`, `crates/symdesk-service/tests/compose_memory.rs:166`) | `cargo test -p symdesk-service --locked --test compose_memory` (2 tests) | the fake `symmemory` shell script, per-call **argv transcript**, values, error wording (`symmemory entity list failed: exit status 2 (stderr: …)`, `signal: killed`, JSON decode wording), 5 s deadline kill |
| `testdata/port/cli/cli-ingest-bodies-process.json` (41 cases/565 steps, `EXPECTED_*` in `tests/cli_ingest_bodies.rs:41-48`; cases `meeting-memory`, `meeting-publish`, `meeting-no-memory`) | `--test cli_ingest_bodies` (5) | fake `symmemory` on PATH; `meeting publish` stdout `&{MeetingEntityID:… RelationsCreated:… FactsPublished:[…] FactsSkipped:…}`, the full-command-line error `failed to publish fact "…": symmemory set --value … --scope project --output json --entities M…`, `symmemory not found on PATH` |
| `testdata/port/cli/cli-bodies-process.json` | `--test cli_bodies` (6) | `symdesk related` with fake tool; decode error `failed to unmarshal symmemory entities: json: cannot unmarshal object into Go value of type []compose.MemoryEntity` |
| `testdata/port/cli/cli-admin-bodies-process.json` (67 cases/642 steps) | `--test cli_admin_bodies` (9) | `symdesk doctor` text and JSON: `symmemory: not found (managed: absent, PATH: absent)`, `workspace_tools[…symmemory…]`, install hint `brew install danieljustus/tap/symmemory` |
| `testdata/port/ai/ask-agent-process.json`, `ask-cancel-process.json` | `--test ask_agent` (2), `ask_cancel` (2) | tool list text contains `desk_related … based on composition with symmemory` |
| `testdata/port/mcp/protocol-process.json`, `tools-process.json`, `symdesk-tools.json`, `render/v2/symdesk-tools.json`, `representative-recording.json` | `mcp_protocol` (2), `mcp_surface`, `mcp_representative` (3), `corekit_mcp_compare` | the **byte-exact tools/list** including the `desk_related` description; `testdata/port/provenance.json` records `symdesk_mcp_tools: 57` |
| `testdata/port/contacts/memorylink.json` | `symdesk-contacts --test memorylink_contracts` (2) | the contact-side link table only (no process) |
| `testdata/port/provenance.json` | `make port-provenance` | sha256 of 234 fixtures; fixtures are never edited or regenerated (`docs/rust-port/cli-additions.md` "Rule") |

Gate: `make port-contract` (= `port-provenance` + `port-contract-frozen`, `Makefile:984`).
**Rule for K1:** none of these bytes may change. The doctor report and the MCP
description text stay as recorded; new surface goes through the declared-additions
mechanism (`docs/rust-port/cli-additions.md`, `crates/symdesk-cli/assets/cli-additions.json`).
A matching `docs/rust-port/mcp-additions.md` **does not exist** in this tree (verified:
`git ls-files | grep -i additions` lists only the CLI additions and Brain's copy), so no
new MCP tool may be added on the Desktop side without first creating that mechanism.

## 4. The Brain memory library vs the need (verified)

### 4.1 `symbrain memory` CLI: no `entity`, different `set`

`brain/rust/symbrain-cli/src/memory_cli.rs:91-103` dispatches only `list`, `search`,
`set`, `delete`, `rules`, `serve`, `query-log`, `sync`; anything else is `unknown
subcommand` (:104-112). **desktop#1403's claim is correct: there is no `entity` verb.**
`symbrain memory set` is `set <content> --kind <kind> [--scope] [--author] [--metadata]
[--entities] [--staged]` with `--kind` required (`memory_cli/help.rs:125-137`,
`memory_cli/write.rs:30-100`); Desktop sends `set --value <v> --scope … --output json
--entities …` and expects `{id,content,scope,entities}` (memory.rs:331-363) while the CLI
prints `{"id","scope","kind","staged"}` (`memory_cli/write_output.rs:13-34`) — no `content`, no `entities`. Interim option (c) would therefore need new
Brain CLI surface (entity verbs, `--value`, a reply shape) **and** would add a Brain CLI
contract that sealed groups `cli-oracle`/`memory-native-oracle` do not cover. Rejected.

### 4.2 The library covers most of it

| Desktop need | `symbrain-memory` API (`brain/rust/symbrain-memory/src`) | Gap |
|---|---|---|
| `entity list` | `Store::entities()` → `Vec<Value>` ordered by `name COLLATE NOCASE, id`, keys `id,name,type,aliases,description,created_by,created_at,updated_at` (entity.rs:13-31) | none: Desktop decodes five fields and `fields()` ignores unknown keys (`crates/symdesk-service/src/gojson.rs:31-54`, which also matches keys case-insensitively — no collision with `created_by` etc.) |
| `entity neighbors <name>` | `Store::graph_neighbors(name, depth)` → `{nodes,edges}`; edges carry `from_entity_id,to_entity_id,relation_type` (+`id,from,to`); start node matched by `name=? NOCASE OR aliases LIKE %x%` (entity.rs:202-278). MCP default depth is 1 (`symbrain-gateway/src/embedded/memory.rs:237-240`) | the legacy `entity neighbors` default depth is unknown (archived binary): **unverified**, assume 1 and pin it |
| `entity show <name>` | `Store::resolve_entity_id(name)` (store.rs:328, name then alias, case-insensitive) returns the id only | **add** `entity_by_name` returning the row |
| `entity add <name> --type T` | none. Entities are created implicitly as type `other`: `cli_entity::link_bytes` (UUID id, cli_entity.rs:9-49) and `Store::relate` (stable-hash id, entity.rs:163-169) | **add** `ensure_entity(name, type, author)` incl. the `entity_create` audit row (pattern at cli_entity.rs:38-40) |
| `entity relate from rel to` | `Store::relate(from, to, relation, action)` (note argument order, entity.rs:148) | **unsafe on existing data**, see §4.3; **add** a name-resolving variant |
| `set --value --scope --entities` | `Store::set_with_options(…, SetOptions{actor, session_id, entities, working, staged})` (model.rs, write.rs:42), CLI path `Store::set_cli(&CliSet…)`; entity linking best-effort via `cli_entity::link_bytes` | returns an id; Desktop's `MemoryRecord{id,content,scope,entities}` is rebuilt with `Store::get(id)` (store.rs:98). **`kind` is mandatory** in the CLI/MCP set paths (`write.rs` `--kind`, `memory_set` `canonical_kind`): Desktop must choose one (recommend `project`; unverified against the legacy default) |
| path resolution | `symbrain_core::paths::memory_data_dir()` (public) and, config-aware, `memory_cli::resolve_db_path` which is **`pub(crate)`** in `symbrain-cli` (paths.rs:12-30: `--db` → `config.database` → `SYMBRAIN_MEMORY_DB_PATH` → `<data>/symbrain/memory/default.db` unless `<data>/symmemory/default.db` holds the data) | **move** the resolver into a library crate (without the `symbrain-cli` dependency) |

The crate also has `entity_candidates::resolve_entity_candidates` and
`entity_resolve::{normalize,best_match,is_pii}` (Unicode-normalised, PII-hint dropping) —
a better basis for `meeting participant candidates` than Desktop's exact/alias loop, but
adopting it changes candidate ranking and is **not** needed for K1 (frozen semantics:
"never fuzzy", memory.rs:45).

### 4.3 Hazard: `Store::relate` against an existing entity (derived from code; not executed)

`relate` computes both endpoint ids as `stable_id(["entity", lowercase(name)])`
(entity.rs:163), runs `INSERT OR IGNORE INTO entities(...)` (:168-169) and then inserts
the relation with those ids (:176-177). `entities.name` is `UNIQUE COLLATE NOCASE`
(`migration/sql/008_entities.sql`), `entity_relations` references `entities(id)`
(`migration/sql/020_entity_relations.sql`) and `PRAGMA foreign_keys=ON` is set on every
connection (`migration.rs:44`). If the name already exists under a different id — which
is the normal case for entities created by `link_bytes` (UUID, cli_entity.rs:28), by sync
(`sync_graph_apply.rs:51,95` uses the stable id, local id wins on merge per
`MEMORY-SYNC-MIGRATION.md`), or by the legacy binary — the insert is ignored and the
relation insert should fail the foreign key. The same bug sits behind the MCP tool
`entity_relate`. **Add a new method instead of changing `relate`**, because
`memory-native-oracle`/`gateway-oracle` seal the MCP behaviour.

## 5. Data location, schema, concurrency

### 5.1 Same file?

Brain opens `<XDG data>/symbrain/memory/default.db`, or `<XDG data>/symmemory/default.db`
when that holds the data (`memory_cli/paths.rs:32-52`, rule #1017). The gateway uses the
same resolution (`symbrain-gateway/src/lib.rs:149-158`, `mcp_cli.rs:103-107`). Desktop
therefore reads the same file as `symbrain mcp` and `symbrain memory …` **provided it
uses the same resolver**; a copy of the rules inside Desktop would drift (config
override `database`, `SYMBRAIN_MEMORY_DB_PATH`, relative XDG roots ignored).
`docs/BACKUP.md:69` names `symmemory.db` — treat as stale until checked against a real
legacy install (**unverified**).

### 5.2 Schema and migrations

34 migrations `brain/rust/symbrain-memory/src/migration/sql/001…034` (`schema_migrations`
table, run on every `Store::open`). WAL, `busy_timeout=5000`, migrations under an
IMMEDIATE transaction (`wal_open.rs`, test `wal_open/tests.rs:119,131`). Opening with
Desktop's linked copy of the crate migrates the shared file forward, exactly as a newer
`symbrain` would. **Unverified:** what an *older* linked crate does against a DB already
migrated by a newer Brain (no downgrade/“newer schema” rejection found in
`migration/runner.rs`; read `catalog.rs` before shipping). Mitigation: Desktop and Brain
ship in one release (§10), so the crate version equals the binary version; keep a test
that opens a DB created by the *previous* release.

### 5.3 Two entity-id schemes

CLI path → UUID (`write::new_uuid`, `cli_entity.rs:28`), MCP/sync/`relate` path → `memory-<sha256[..32]>`
(`stable_id`, `entity.rs:269-278`; `write.rs:123`). Desktop persists ids in note frontmatter
(`entity_id`) and in `memory_links` (contacts). Never derive ids in Desktop; always
resolve by name through the new `entity_by_name`/`ensure_entity` and store what the store
returns.

### 5.4 Concurrency

Two processes (Desktop CLI + `symbrain mcp`/`memory serve`) on one WAL file is the
existing situation of Brain's own CLI vs gateway (same DB, #1017). Inside one process
`Store` is a `Mutex<Connection>`. A long-lived `symdesk serve` would hold one connection
(open lazily, not at start-up, so a server without memory pays nothing). SQLite cannot be
interrupted by Desktop's `run_bounded` deadline model: bounding comes from
`busy_timeout`; a hung write cannot be killed as the 5 s `signal: killed` case in
`compose-memory.json` implies — run the embedded calls on a worker thread and map a
timeout to the same error text only in the process adapter.

## 6. Option analysis

**(a) Cross-workspace path dependency now.** Blockers, each reproduced here:

1. **Workspace auto-membership.** Verified in a scratch copy: adding
   `symbrain-memory = { path = "../../brain/rust/symbrain-memory" }` to `symdesk-service`
   without `exclude` fails with `error inheriting version from workspace root manifest's
   workspace.package.version … was not defined` (cargo pulls path dependencies below the
   root into the Desktop workspace). With `exclude = ["brain"]` in the root `Cargo.toml`
   the crate keeps resolving against `brain/Cargo.toml` (precedent: `brain/browse` already
   depends on `../../../rust/symaira-cutover`, `brain/browse/crates/symbrowse-cli/Cargo.toml:27`).
2. **`links = "sqlite3"` conflict** (hard error): `rusqlite =0.41.1` / `libsqlite3-sys
   0.39.1` (Desktop; also forced by CoreKit `symaira-core-sqlite` at tags v0.23.0 **and**
   v0.23.1, `rust/symaira-core-sqlite/Cargo.toml:11`) vs `rusqlite 0.42.0` /
   `libsqlite3-sys 0.40.0` (Brain). Error text reproduced: *package `libsqlite3-sys`
   links to the native library `sqlite3`, but it conflicts with a previous package*.
   Both bundle **SQLite 3.54.1** (`sqlite3/sqlite3.h` in the registry sources of
   0.39.1 and 0.40.0), so the engine is the same; only the binding differs.
3. **Feature unification.** Brain's `symbrain-memory` requests `rusqlite` features
   `bundled, functions` with defaults on; Desktop uses `default-features=false, bundled`.
   `symbrain-usage` additionally needs `hooks`. The crate needs `functions`
   (`sync_time::register`, store.rs `configure`). In Desktop's graph `serde_json` gains
   nothing new for `symbrain-memory` except that **`preserve_order` applies to it**
   (Desktop's workspace dep): `Store::entities()` and `graph_neighbors()` build `json!`
   objects whose key order then follows the literal (entity.rs:15-23) — harmless for
   Desktop (it decodes by key) but it means the crate is compiled with a different
   feature set than in Brain's own CI. Brain's tests only run in Brain's workspace
   (`make -C brain rust-check`), so the Desktop build is covered by Desktop's tests
   against the *adapter*, not by the crate's own suite.
4. **Version pins.** Brain declares carets, Desktop exact pins; the closure of
   `symbrain-memory` is 209 crates; against Desktop's lock only
   `hashlink, rsqlite-vfs, sqlite-wasm-rs` (rusqlite default features),
   `symbrain-{activity,core,memory,policy}`, `tempfile`, `toml_edit` are new, and
   `zeroize 1.9.0→1.9.1` moves (exact pin `=1.9.1` in `symbrain-memory/Cargo.toml`).
   Computed with `cargo metadata` on a scratch copy **after** setting the Brain workspace
   `rusqlite` to `=0.41.1`: "Locking 10 packages", only `zeroize` changed on the
   Desktop side. Desktop's `cargo-deny` licence list would need to accept the new crates
   (not checked).

**(b) After K2 (one workspace).** Removes blockers 1, 3, 4 but couples K1 to the largest
and riskiest change (`preserve_order`, panic profile, see `k2-workspace.md`); do not
wait for it.

**(c) Subprocess to `symbrain memory`.** Not possible without new Brain CLI surface
(§4.1). Even with it, the process seam is exactly what the contract wants removed.

**Recommended:** (a), after the rusqlite alignment, as a second adapter.

## 7. Design of the slice

> **Partly superseded by §11.** The selection rule for `auto` (existence-gated, never creates a
> database, falls back with its reason) is §11.2, and the published-fact metadata below no
> longer carries `fact_sha256` (§11.4). Read the bullets below as the original design;
> §11 is the implemented contract.

```
crates/symdesk-service/src/memory.rs        (unchanged functions = process backend)
crates/symdesk-service/src/memory_port.rs   NEW trait MemoryPort { list_entities, neighbors, show,
                                            ensure, relate, set } + ProcessPort (wraps today's fns)
crates/symdesk-service/src/memory_store.rs  NEW EmbeddedPort over symbrain_memory::Store
                                            (cargo feature `embedded-memory`, default off until P5)
```

* Selection: `SYMDESK_MEMORY=process|embedded|auto` (default `process` until the flip; `auto` since P4, §11.0).
  `auto` = embedded when the DB resolves, else process, else "unavailable" *(superseded:
  §11.2 — embedded only when the database file already exists and opens)*. The existing
  gates (`meeting_cli.rs:1110`, `related_cli.rs:98-107`) become "port available".
* Error texts of the **process** port are untouched (they are the fixture). The embedded
  port gets its own, un-frozen messages.
* Provenance (contract §4: "Define deletion/refresh behavior for derived context"):
  the process `set` carries no source reference (args at memory.rs:337-344). The embedded
  `set` writes `actor = "desk:meeting"`, `metadata = {source:"symdesk", source_ref:<note
  path>}` *(the original design also carried `fact_sha256:<hex>`; removed, §11.4)* — additive; the note
  keeps its own sha256 ledger
  (`symmeet_published_facts`, `VAULT.md:205`). Deleting a meeting's published facts
  and refreshing after a note edit then becomes a query on `metadata.source_ref`
  (new, optional follow-up; not required for the seam).
* No secret values: `meeting publish` text already passes the store's PII redaction
  (`VAULT.md:209`, `symbrain-memory/src/pii.rs`); keep, and add a test that a
  credential-shaped fact is redacted through the embedded path.
* Doctor/Discover: leave the recorded doctor bytes alone. Add embedded-memory status to a
  **new additive command** declared in `cli-additions.json` (e.g. `symdesk memory
  status`), and let the Swift Discover card read that. Rewriting the `symmemory` line in
  `doctor` is a fixture change and needs the decision in `plan.md` (D3).

## 8. Fixture handling and acceptance

* Process port + fakes: unchanged; `make port-contract` must stay green at every step.
  The test harness `crates/test-support/process_env.rs` (`isolated_env`, `env_clear`) is
  not a fixture; at the flip it sets `SYMDESK_MEMORY=process`, exactly like the existing
  `SYMDESK_PRE_RUST_BACKUP=off` precedent (process_env.rs:14-17). The HOME snapshots of
  `cli_ingest_bodies` (192) would otherwise see a created memory DB.
* New tests (not frozen): an `EmbeddedPort` differential that replays the **same 30
  `compose-memory.json` calls** semantically (values, not argv/error wording) against a
  temp DB; relate-on-existing-entity regression; concurrent open from two processes;
  open of a DB created by the previous schema.
* Brain side: new unit tests only; `make -C brain rust-check memory-oracle-check` must
  stay green with **no** sealed fixture touched (`git diff --name-only … -- brain/rust
  brain/scripts/oracle-freeze` lists no fixture).
* Closing desktop#1403: its acceptance ("no reference to the standalone binary in
  non-test code and UI; doctor/Discover hint that works on a clean machine") conflicts
  with the frozen doctor bytes until D3 is decided; the process adapter itself cannot
  disappear before the flip either.

## 9. Interaction with R4 (managed manifest)

K1 does not touch `brain/rust/symbrain-managed/assets/manifest.json`. After K1 the
Desktop binary no longer needs a sibling `symmemory`, but the manifest's `symdesk` entry
is about Brain *installing* `symdesk` as a managed core, which K3 decides (see
`k3-mcp.md` §8).

## 10. Open items (labelled)

* Unverified: legacy `entity neighbors` default depth; legacy `set` default kind;
  downgrade behaviour of the migration runner;
  whether `symbrain-memory` compiles against `rusqlite 0.41.1` (resolution verified,
  compilation not — spike `cargo check -p symbrain-memory` in a scratch copy first);
  `docs/BACKUP.md` file name.
* Not run: no build, no test, no `cargo update` in the repository; scratch resolution
  experiments lived under the Hermes scratch directory only.

## 11. Build, selection, resolution and known limits (P3 review fixes)

Status: implementation notes for the opt-in embedded backend. Brain's `graph_neighbors`
start-node defect (review I-2) is fixed in `brain/rust/symbrain-memory` (same branch).

### 11.0 Status after P4 (the flip)

* **Default selection is `auto`** (an unset or empty `SYMDESK_MEMORY`). The embedded backend is used only when the
  Brain memory database already exists; otherwise the `symmemory` program when it is on `PATH`; otherwise "memory
  unavailable" (the frozen `symmemory not found on PATH` text). Desktop without Brain keeps working, and `auto`
  creates nothing.
* **`embedded-memory` is a default feature of `symdesk-cli`**, so `make build` and the release archives include it.
  The process-only configuration is `--no-default-features` (CI tests both).
* **Frozen replays stay on the process path:** `crates/test-support/process_env.rs` `isolated_env` sets
  `SYMDESK_MEMORY=process` (the same device as `SYMDESK_PRE_RUST_BACKUP=off`). No fixture byte and no
  `frozen-contract.json` count changed; `testdata/port/**` is untouched.
* **`symdesk doctor` is unchanged** (decision D3): its recorded `symmemory` line and Homebrew hint stay. The memory
  state is the new additive command **`symdesk memory status [--json]`** (declared in `cli-additions.json`): the
  configured mode, the backend in use (`embedded`, `process`, `none`), the resolved database path, whether it exists,
  the schema state (`absent`, `current`, `older`, `newer`, `unreadable`, `unchecked`, `not_compiled`), the embedded
  failure when one was met, `schema_action`, `schema_check` (below), whether `symmemory` is on `PATH`, and the reason
  when unavailable.
  **It performs no write and never opens the user's database with SQLite** (data safety: the app calls it whenever
  Discover opens): no schema migration, no `chmod`, no lock, and no database, `-wal`, `-shm` or directory entry is
  created, removed or changed, in any WAL state, whatever else this process or another one has open (the tests compare
  bytes, mode, mtime and listing of the whole fixture tree across the call; an earlier design that opened the original
  read-only, even with `immutable`/`readonly_shm`, could still touch a shared-memory mapping that a store in the same
  process held, or recreate a `-wal` that a writer removed at that moment, and was dropped for that reason). The schema
  is read from a **private snapshot copy** (`memory_store::look`, `Inspect::WriteFree`):
  1. the main file and, if present, the `-wal` are stat-ed (the `-shm` is never read, mapped or copied; SQLite rebuilds
     the index from the log in the copy);
  2. above **512 MiB** for both together (`SNAPSHOT_MAX_BYTES`) nothing is copied: `schema_check` is `too_large`;
  3. both are copied with plain `O_RDONLY` reads (no lock taken, no mmap) into a new `0700` directory
     `symdesk-memory-status-*` under the process temp directory (`TMPDIR`; as much temporary space as the files take,
     removed again on every path, including errors; a process killed in between can leave one behind);
  4. the originals are stat-ed again (size, identity, mtime, ctime, `-wal` present or not); if anything changed, the
     copy is discarded and the look retried once, then `schema_check` is `changed_during_check` (a writer is busy);
  5. only the copy is opened, with an ordinary connection (it is private, so SQLite may replay the log, create its own
     `-shm` and checkpoint there), and the recorded migrations are read: a log that only holds an older schema is seen.

  `schema_check` is the machine-readable reason behind `schema_state`: `read` (the snapshot was read, any state,
  including "not a database"), `too_large`, `changed_during_check`, `copy_unreadable` (the temp directory could not be
  created or filled, or SQLite could not open the copy) and `not_readable` (the original or its `-wal` cannot be read,
  or its metadata failed: a real permission problem, state `unreadable` or `unchecked` as before). `too_large`,
  `changed_during_check` and `copy_unreadable` make `schema_state` `unchecked` and the prediction conservative:
  `schema_action` is `refuse` and `available` is false although the next command may well open the database. The
  macOS card tells those from permission problems (it says the database could not be inspected without changing
  anything and that a real memory command may still open it). The only thing a read changes on the originals is their
  access time. Metadata and permission errors on the originals keep the earlier behaviour. It *predicts* the selection
  the next memory command will make: `select_inner` is the
  single selection routine and `select_detailed` runs it with the real open (`Inspect::ForOpen`), `predict_detailed`
  without (`Inspect::WriteFree`). Both ask `memory_store::plan_open` for the same existence check, **Brain's own
  directory rule** (`symbrain_memory::check_database_directory`, the walk `Store::open` runs: Go-style path cleaning,
  logical `PWD`, non-root symlink and non-directory refused; Desktop does not restate it) and the same schema
  refusals (newer, unreadable). **The real selection refuses nothing else**: whether Brain's open can write (directory,
  `-wal`/`-shm`, file) is decided by that open, so an existing current database with writable `-wal`/`-shm` opens even
  in a read-only directory, as it does under Brain. Only the status adds a prediction of those write permissions
  (directory writable unless the file is in WAL mode and both siblings exist; file and siblings writable when an older
  schema must migrate), checked against Brain's real `Store::open` for the tested fixtures; for such a refusal the
  status text is its own while the real command reports Brain's error (same outcome, different words).
  `schema_action` is `none`, `migrate_on_first_use` (an older database that the first command that opens it will update)
  or `refuse` (the open is refused and the file is left as it is). An unavailable backend exits 0.
  `tests/memory_status.rs` proves, for each fixture state and mode, that the fixture tree (names, modes, mtimes, sizes,
  content hashes) is identical after status, for WAL-only, SHM-only and both-present fixtures, with a writer held open
  in another process, with a `symbrain_memory::Store` opened directly in the same process, with a store opened
  through `memory_store::open` and probed through another spelling of its path, with a writer in another process that
  repeatedly checkpoints and removes the `-wal` (acknowledged phases and free-running), and, through the seams
  `memory_store::ProbeHooks`, with the `-wal` removed or checkpointed between the measuring and the copying, files
  changing once and twice, the size limit at and one byte over, an unusable temp directory, an unopenable copy and
  unreadable originals; that the private directory is `0700`, holds no `-shm` and is gone afterwards; that the real
  selection (`select_detailed`) on a
  copy picks the same backend (with the same texts, except a predicted write failure) and changes the copy exactly as
  `schema_action` says, and that Brain's own `Store::open` on a second copy agrees with the prediction.
  `tests/memory_store_path_rule.rs` runs status, the real selection and `Store::open` in a child process with a chosen
  working directory and `PWD` for `link/..`, relative paths and a symlinked logical `PWD`, and requires one verdict
  and one error text.
* **Reads still migrate an older database forward** (open question of §11.4, decided: keep). Brain would do the same
  on its next open; a read-only open is not offered by Brain's `Store`. The migration happens in the first memory
  *command*, not in `memory status`: status reports `older` with `schema_action: migrate_on_first_use` and leaves the
  file alone. Brain's open also sets WAL and file mode `0600` (a command, not status, does that); status may run
  `symmemory version --json` once.
  **Residual:** the answer is a prediction. If the database is changed between status and the next command (Brain
  migrates or upgrades it, its permissions change, it is removed or replaced), the command may choose differently. The
  directory rule is Brain's own code (`check_database_directory`), the write-permission prediction models Brain's
  WAL setup and migration and is kept honest by the consistency test above, a file owned by another user (where
  Brain's `chmod` fails) is not modelled, and a database that cannot be snapshotted (above 512 MiB, files changing
  under two attempts in a row, no usable temp directory) is conservatively predicted as refused although the next
  command may open it. The snapshot copies only the main file and the `-wal`: a rollback-journal database with a hot
  `-journal` is read as it lies (Brain's store is WAL). The temp directory of a status that is killed mid-copy stays
  behind.
* The macOS app reads `symdesk memory status --json` (the Discover card); the `ManagedTool` entry and the card no
  longer point at the archived `symmemory` repository or tap.

### 11.1 Build

* Default (shipped) build: `cargo build -p symdesk-cli` includes the embedded memory (default feature).
  `cargo build -p symdesk-cli --no-default-features` is the process-only build: `SYMDESK_MEMORY=embedded` fails with
  a message naming the feature and `auto` is the `symmemory` process path.
* Tests for the embedded arms of the service crate run with `cargo test -p symdesk-service --features embedded-memory`
  (or any run that also selects `symdesk-cli`, which turns the feature on by default).
* CI runs the default configuration (`cargo test -p symdesk-service -p symdesk-core
  -p symdesk-contacts -p symdesk-cli --locked`), the same with `--no-default-features`, and the `--all-features`
  workspace run.

### 11.2 Selection (`SYMDESK_MEMORY`)

* `auto` (default, and unset): see below. `process`: unchanged; the `symmemory` process adapter.
* `embedded`: validates an existing database (refuses a newer schema, migrates an older one)
  and creates nothing at selection. Reads of a missing database are empty (`list` returns no
  rows; `show`/`related` of a name are "not found"); the first write creates it. Whether the
  file exists is an error-preserving check: a metadata or permission failure (for example a
  parent directory without search permission) is an error, never an empty store, so explicit
  `embedded` reads fail instead of returning empty.
* `auto` (the default): embedded only when the database file already exists and opens; otherwise process
  when `symmemory` is on PATH; otherwise unavailable with the frozen text. `auto` never
  creates a database. A refused or unopenable existing database falls back to process,
  and the reason is appended to the unavailable text when neither backend is usable. A
  metadata failure on the database path is treated the same way (an embedded-open failure with
  its reason), not as an absent database.

### 11.3 Database resolution (matches `symbrain mcp`)

Desktop opens the database `symbrain mcp` opens (`symdesk_service::memory_store::default_database`):

1. `SYMBRAIN_MEMORY_DB` if set and non-empty (the gateway also checks it first; the gateway
   would fail on an empty value, Desktop treats an empty value as unset);
2. otherwise `symbrain_core::paths::resolve_memory_db_path` in the same precedence the gateway
   uses: configured `database.path` (`$XDG_CONFIG_HOME/symmemory/config.toml`, then
   `./.symmemory.toml`, then `SYMMEMORY_DATABASE_PATH`), then `SYMBRAIN_MEMORY_DB_PATH`, then
   `$XDG_DATA_HOME/symbrain/memory/default.db`.

Deviations, deliberate: the gateway caches its configuration once per process; Desktop loads
it on every call (`resolve_memory_db_path_uncached`), so a long-lived `symdesk serve` or
`symdesk mcp` follows config edits. Project config (`.symmemory.toml`) is read from the
current working directory, as the gateway reads it, so the database follows the directory the
process was started in. `crates/symdesk-service/tests/memory_resolution.rs` checks the two
resolvers in fresh child processes for: no configuration, `SYMBRAIN_MEMORY_DB`,
`SYMBRAIN_MEMORY_DB_PATH`, the global config file, the precedence between them, and the
project config file.

### 11.4 Known limits

* **Schema check and migrating open are not atomic (review I-5, I-7).** Desktop checks the
  recorded migrations read-only, opens the store (which migrates), then checks again. A newer
  Brain that records its migration between the first check and the open is detected by the
  second check: the handle is refused and not cached, but the open's writes (the known
  migrations, idempotent) are not undone. Brain's checked open (refuse inside the same
  transaction as `runner::apply`) is the follow-up that closes the window. Not covered by a test
  (the race needs a scheduler hook).
* **Reads never create, with a residual race (RR-2).** Brain's `Store::open` has no
  non-creating mode, so Desktop checks that the file exists and then opens it; the two steps
  are not atomic. If another process removes the file in between, that open creates a new
  empty database. The window is the same kind as the schema-check/open race above and has no
  test (it needs a scheduler hook). The follow-up is a non-creating open in Brain.
* **An older Brain migrates forward.** Brain's runner accepts and ignores recorded versions it
  does not know (`symbrain_memory_alone_accepts_a_newer_schema_so_desktop_must_refuse`). Desktop
  and Brain are acceptable together only in one release. A mixed install (new symdesk, older
  symbrain) has no guarantee until a Brain release refuses newer schemas. Read commands migrate
  an older database forward too (decided at the P4 flip: keep; `memory status` does not, it only predicts it).
* **Write failures after selection are not retried through process.** `auto` chooses a backend
  before the command runs; a `set` or `relate` that fails in embedded mode (for example the
  64 KiB validation limit, a busy timeout after 5 s) is reported, not re-run with `symmemory`.
* **Non-transactional relate (M-1).** `relate_entities` runs three statements: ensure `from`,
  ensure `to`, relate. A failure between them can leave endpoints without the relation. The
  retry is idempotent. `relate_named` itself is one transaction.
* **Implicit endpoints are typed `other` (M-2)** as in Brain's own writers. Whether the legacy
  `symmemory` created typed endpoints is unverified (the binary is retired).
* **Redaction (M-3).** The embedded `set` redacts the fact content, the metadata and the
  `entities` list it links by (Brain `write.rs`). Entity names passed to `ensure_entity` and
  `relate_entities` are stored as given. The process path does not redact in Desktop; whether
  the retired `symmemory` redacted names is unverified, so no name redaction is added here.
  The redaction test covers one pattern class.
* **Provenance hash removed (I-3).** The store keeps `source` and `source_ref`. The note ledger's
  `symmeet_published_facts` hash is the only fact hash; it is unchanged.
* **Schema probe (M-4).** The known-migrations set is Brain's own list (`symbrain_memory::known_migrations()`, the
  set a fresh store records), returned on every call; no store is opened or created to compute it, and it does not
  depend on the working directory.
* **Permission window (M-5).** A new database is created by Brain's `Store::open` with the umask
  mode and chmod-ed to 0600 after migration; its schema is the only content in that window.
  Brain follow-up: restrict before the first write.
* **No per-call deadline for embedded calls (M-12).** Writes wait at most the 5 s busy timeout;
  the process path has 5/10/15 s deadlines. Revisit for `serve` (P8).
* **Reason swallowed in `related` (M-9).** In `auto`, an unavailable backend yields an empty
  `related` result as before; the reason is not printed.
* **Dependencies.** The Brain path dependencies carry no version (cargo-deny
  `[bans] allow-wildcard-paths = true`, §11.5). The nine new lock packages add no new sources;
  `deny.toml` has no entries for them (not needed; cargo-deny reports the sources as ok) (M-10,
  M-11).
* **Alias ties.** `graph_neighbors` starts at the entity `entity_by_name` returns, using the
  same `cli_entity::resolve` (exact name, then `entities_aliases`). When two entities share an
  alias, the first row in the store's index order wins, as it does for `entity_by_name`.
* **Cached store across paths.** The process-wide store cache holds one database; a second
  database in the same process reopens (runs the schema checks again).
* **Schema probe busy timeout (review I-4, corrected).** The review found no busy timeout on
  the read-only probe. `rusqlite` already sets a 5 s busy timeout on every connection it opens
  (`rusqlite-0.41.1/src/inner_connection.rs`), so the probe waited before this change too. The
  probe now sets 5 s explicitly. Test `the_schema_probe_waits_for_a_lock_holder_within_the_busy_timeout`
  holds an exclusive rollback-journal lock for 1 s; with the timeout set to zero it fails
  (`fix-desk-5-mutation-probe-busy-zero.log`). Setting it to zero is the only way to see
  the failure; removing the explicit call alone stays green, because the crate default applies.

### 11.5 Version pins

The path dependencies on Brain carry no `version =` requirement. `deny.toml` sets
`[bans] allow-wildcard-paths = true` (cargo-deny 0.20.2, the version CI installs). The
alternative (adding `scripts/release/set_version.py` sites for the Desktop lock entries) was not
needed; Brain's version moves with `brain/Cargo.toml` and a path dependency follows it.
