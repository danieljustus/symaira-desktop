# K3 — One MCP entry point with profiles

Status: design inventory (package I3), implemented as package P7 on `umbau/p7-desk-alias`: the core `desk` alias, its universe and the `vault_health` rename are in `brain/`, operator notes in `brain/README.md` ("Document tools: the `desk` alias"). Desktop is unchanged. Base `582b48ecf`. P7-fix (review findings) is on the same branch: it records the binary lookup order, the drift-group rule, the data-egress note and the minors. Contract: §10 step 4 "one MCP
entry point", "exposure policy still decides what each agent profile may see, now
including document tools, and call-time enforcement stays a separate layer behind a
module boundary"; retained names `symdesk`, `symbrain`, all MCP tool names.
"Verified" = read in this tree or run for this document; scratch experiments only.

## 1. Recommendation (one paragraph)

Make `symdesk mcp` a **bundled worker of the Brain gateway under a new core alias
`desk`**, exactly the pattern used for `operate` and `scope` (`BUNDLED_WORKERS`,
`brain/rust/symbrain-cli/src/mcp_cli.rs:406`): the gateway spawns
`symdesk mcp` (read-only; `--allow-write` only when the profile explicitly asks for write
tools), the document tools become catalog entries of alias `desk`, a closed universe
(the 29/57 recorded names plus the 8 room additions: 65) is **default-deny with an explicit `tools_allow`**, and
nothing on the Desktop side changes (its tool list is byte-pinned). Do not link the MCP
code in-process yet. Two concrete problems must be solved first: **(1) a hard name
collision** — Desktop's `vault_health` and the credential vault's `health`
(namespaced to `vault_health`) cannot share a catalog and the gateway refuses to start
when both are enabled; **(2) `desk_related` reaches Brain's memory store behind the
profile's `memory` setting**, a bypass of exposure policy unless it is made dependent
on it. Guard stays outside the gateway (no dependency edge today) and keeps seeing these
tools as ordinary MCP calls.

## 2. How `symbrain mcp` works today (verified)

* Entry: `symbrain mcp --profile <name> | --profile-file <path> [--vault-agent <name>]`
  (usage text `mcp_cli.rs:32`; `serve` is a deprecated alias, `lib.rs:108-109`).
* Profile = `brain/rust/symbrain-policy`: per-alias `ServerConfig { enabled, mode,
  tools_allow, tools_deny, command, args, url, access, tools_read, tools_write }`
  (`profile/mod.rs:66-96`). **Core aliases** (`CORE_SERVER_ALIASES`:
  `vault, memory, skills, usage, operate, scope, desk`, `constants.rs:14`) are evaluated
  against closed tool universes/presets (`policy/presets.rs`, `policy/eval.rs`);
  everything else is a **foreign server** evaluated by filter (`policy/foreign.rs`):
  `access` read|write (default write), classification via `tools_read`/`tools_write` →
  `readOnlyHint` → default write, then `tools_allow`/`tools_deny`.
  `operate` and `scope` are "opt-in twice: enabling the module does not grant tools; each
  exposed tool must be explicitly allowlisted" (`eval.rs:62`, universes
  `OPERATE_TOOLS` 3 tools, `SCOPE_TOOLS` 7 tools, `presets.rs:53-62`).
* Backends (`mcp_cli.rs` `build_backends`): `vault` → `symvault serve --stdio --agent
  <a> --allow-locked` (`vault_child_args`, :319); bundled workers `operate`/`scope` → `<bin> serve`;
  foreign servers → `command`+`args` through `symbrain_broker::discover` (url-only
  entries are skipped with a stderr warning). Binary search order: for bundled workers (`symbrowse|symoperate|symscope|symdesk`) the configured `binary_path` override, then a verified `setup --from-source` build in `~/.symaira/bin`, then the directory of the running executable (symlinks resolved), then `PATH` (absolute entries only), and only last `~/.symaira/bin` (a stale managed copy never shadows the shipped or `PATH` copy). Other children (`symvault`, foreign servers) keep `~/.symaira/bin` ahead of `PATH` (`symbrain-broker/src/locate.rs`, `client.rs:81-110`). `env: None` means the child
  **inherits** the environment (`client.rs:235` clears only for `Some`).
* Memory, skills, usage and activity are **not** children: `Gateway::with_memory_db`
  opens `symbrain_memory::Store` in-process at `resolve_db_path` (`lib.rs:149-170`,
  `mcp_cli.rs:103-107`) and serves `memory_*`, `entity_*`, `graph_neighbors`,
  `query_log`, `activity_*` (`embedded/catalog.rs:5-19`) and `skills_*`.
* Catalog (`symbrain-gateway/src/catalog.rs:27-97`): for every enabled backend call
  `tools/list`, evaluate policy, build **one** `Catalog` over **all live tools including
  hidden ones**; `Catalog::build` rejects any duplicate *namespaced* name as a hard
  startup error (`symbrain-catalog/src/lib.rs:118-125`, message `catalog: tool name "x"
  collision: already registered by server "a", cannot add from "b"`). Only the
  `vault` alias is prefixed (`vault_`, skipped when the name already starts with
  `vault_|memory_|entity_|graph_`, `lib.rs:185-197`); all other aliases keep original names.
  `tools/list` = `bootstrap`, `patterns`, `get_ai_usage` (if allowed), exposed catalog
  entries, embedded tools (`symbrain-gateway/src/lib.rs:275-285`). A failing backend `tools/list` is a
  degradation, not a startup failure (`catalog.rs:40-51`).
* Broker (`mcp_cli.rs:446-462`): `init_timeout 10 s`, **`call_timeout 30 s`**,
  `max_restarts 3`, backoff 1 s, `shutdown_timeout 5 s`; newline-delimited JSON-RPC
  (`client.rs:423,496`), protocol `2024-11-05` (`symbrain-mcp/src/model.rs:9`).
* Audit: lightweight JSONL log per profile (`symbrain-audit`); `client_id` identity
  injection applies to memory (`lib.rs` `identity_injection`).
* Frozen groups that touch this: `policy-oracle`, `catalog-oracle`, `gateway-oracle`,
  `mcp-oracle`, `broker-oracle`, `managed-oracle`, `cli-oracle`, `init-oracle`
  (`brain/scripts/oracle-freeze/registry.json`, `make -C brain *-oracle-check`).
  Fixtures that mention the optional aliases: `cli_tree_expectations.json`,
  `config_harness_go_shapes.json`, `init_differential_go.{darwin,linux}.json`,
  `gateway_cases.json`, `symbrain-policy/tests/fixtures/oracle_expectations.json`.

## 3. How `symdesk mcp` works (verified)

* Entry `symdesk mcp [--allow-write[=bool]]` (`crates/symdesk-cli/src/main.rs:726-737`),
  vault from `--vault`, `SYMDESK_VAULT`, or config (`mcp.rs:174`, unset →
  `vault path not configured…` mapped at :893). Stdio only; line **or**
  Content-Length framed responses (`ResponseMode`, `mcp.rs:1072-1077`), 1 MiB message cap
  (`MAX_MESSAGE_BYTES`), protocol `2024-11-05` (`mcp.rs:31`).
* Catalog = two byte-pinned JSON assets: `crates/symdesk-cli/src/mcp/assets/tools-read-only.json`
  (**29** tools) and `tools-read-write.json` (**57**), chosen by `allow_write`
  (`mcp.rs:960-964`); `initialize` reports `capabilities: read_only|read_write`
  (`mcp.rs:484`). Read tools carry `annotations.readOnlyHint = true`. Read-only names:
  `desk_status, desk_ls, desk_search, vault_timeline, desk_props, desk_backlinks,
  desk_ask, desk_transform, desk_docs, docs_review, docs_similar, vault_health,
  desk_related, desk_diagram, desk_ingest_jobs, desk_rules_list, meeting_list,
  meeting_get, desk_read_result, notebook_list, notebook_get, notebook_ask,
  desk_dataset_list, desk_dataset_describe, desk_dataset_query, list_jobs,
  list_documents, search_documents, list_rules`. The write catalog adds e.g.
  `desk_note_new, desk_ingest, desk_clip, desk_export, desk_asset_store,
  desk_dataset_sync, notebook_create/_add_source/_remove_source, split/merge/rotate_pdf`
  and legacy aliases (`ingest_file, reocr, add_rule, delete_rule`).
* Unknown or not-enabled tool → `-32601 Unknown tool` (`mcp.rs:440-460`, fall-through `:606`): the server
  itself enforces read-only; a gateway that spawns it without `--allow-write` has two
  independent layers.
* Frozen: `testdata/port/mcp/{symdesk-tools,tools-process,protocol-process,
  representative-recording,read-process,write-process,calls-process}.json`,
  `render/v2/symdesk-tools.json`; replay counts `mcp_protocol 2, mcp_calls 3,
  mcp_write 3, mcp_representative 3`; `provenance.json` `surface_counts.symdesk_mcp_tools
  = 57`. **The additions mechanism for MCP exists** (verified at `582b48ecf`): `crates/symdesk-cli/src/mcp/assets/tools-additions.json` (schema 1, 8 `room_*` entries: 4 read-only, 4 write) and `docs/rust-port/mcp-additions.md`. The recorded 29/57 catalogs stay byte-pinned. The 4 read-only additions are advertised without `--allow-write`, and the 4 write additions with it. The plan must not add or rename a Desktop tool; everything below is gateway-side.

## 4. How a profile exposes document tools

Today (no code change) a profile can already declare a **foreign server**:

```toml
[servers.desk]
enabled = true
command = "symdesk"
args    = ["mcp"]              # read-only server
access  = "read"
tools_allow = ["desk_search", "desk_ls", "desk_docs"]
```

`build_backends` resolves `symdesk` via `broker::discover` and the foreign filter model
applies. Limits of that route (all verified in code): (a) default is `access=write` and
an empty `tools_allow` exposes everything the child lists — not default-deny; (b) no
guard against the `vault_health` collision (§5.1); (c) no knowledge that `desk_related`
touches memory (§5.2); (d) a user-defined foreign alias named `desk` would silently
become a core alias once K3 lands (migration note); (e) the live stdio handshake between
the broker (newline framing, `initialize` then `notifications/initialized`,
`client.rs:296-305`) and `symdesk mcp` (line mode is supported) is **unverified** — run
a smoke test first.

Target: alias `desk` is a **core alias** with

* `universe_for("desk")` = the 57 recorded names (a new constant list, regenerated from
  `tools-read-write.json` by a test so it cannot drift),
* evaluation like `operate/scope`: enabled but empty `tools_allow` exposes nothing
  (`eval.rs:62` pattern); optional later presets `read_only`/`read_write`,
* child args: `["mcp"]`, plus `"--allow-write"` **only** if the allowlist contains a
  write-class tool (write class = absent from the 29-name read set); a read-only profile
  therefore never receives a write-capable child (second, independent layer),
* vault selection: `servers.desk.vault = "<path>"` → `--vault`; otherwise the child
  inherits `SYMDESK_VAULT`/config,
* `call_timeout`: raise per alias (e.g. 120 s). Desktop tools legitimately run long
  (`desk_ask` with a local model, `desk_ingest`, PDF operations); with the fixed 30 s of
  `insert_managed` (`mcp_cli.rs:457`) they would time out. **Unverified** which tools
  exceed 30 s; measure before choosing.

Because Brain enforces *exposure* and Desktop enforces *read/write capability* in its own
server, the effective permission is the intersection of both — good defence in depth,
but also two places to keep in sync (the list-derivation test above is the guard).

## 5. Two defects found while checking

### 5.1 Name collision `vault_health`

Desktop exposes `vault_health` ("Scans the Markdown vault for parse errors, missing
frontmatter, broken wikilinks…", read-only; `tools-read-only.json`). Brain's credential
alias exposes `health` (in both `request_only` and `full` presets,
`presets.rs:10-25`), which `namespace("health","vault_")` turns into `vault_health`
(`catalog/lib.rs:189-197`). `Catalog::build` registers every live tool before policy,
so with `vault` and `desk` both enabled the gateway fails at startup (`symbrain mcp:
build gateway: catalog: tool name "vault_health" collision…`, exit `NO_INPUT`,
`mcp_cli.rs:114`). No other Desktop name collides with Brain's embedded or worker
tools (checked against `MEMORY_TOOLS`, `ACTIVITY_TOOLS`, `SKILLS_TOOLS`, `bootstrap`,
`patterns`, `get_ai_usage`, operate/scope universes). Both names are "retained", so one
must be renamed **in the unified entry only**:

* Option 1 (recommended): per-alias rename table on the `desk` worker —
  `vault_health` → `desk_vault_health`; `symdesk mcp` stays byte-identical, the credential
  tool keeps `vault_health`, and the renamed name never existed anywhere, so no caller
  breaks. Add a test that asserts the table is the only divergence between
  `tools-read-write.json` and the `desk` catalog.
* Option 2: relax `Catalog::build` to detect collisions among exposed entries only. Less
  intrusive for names, but changes the semantics pinned by `catalog-oracle` /
  `collision_preserves_first_owner_and_exact_message` for hidden tools — unverified
  whether a sealed case covers hidden-vs-exposed collisions.
* Decision needed: `plan.md` D4.

### 5.2 `desk_related` bypasses the memory profile

`desk_related` (read-only, in both catalogs) calls `related_cli::related`
(`service_tools.rs:91-98`), which lists entities and neighbours from the memory store
(`related_cli.rs:98-175`; K1 makes that the embedded store). A profile with `memory`
disabled but `desk_related` allowed would read the entity graph through the document
side. Rule for the `desk` evaluator: `desk_related` is exposed only if `servers.memory`
is enabled **and** `entity_list` and `graph_neighbors` are exposed for the same profile
(otherwise hidden with verdict explanation). The transcript/people-bearing tools
(`meeting_get`, `meeting_list`, `notebook_ask`, `desk_ask`) are likewise default-deny via
the allowlist; document that `desk_ask` sends vault content to the configured model
(local Ollama or an external provider, `docs/rust-port` ai notes) — an exposure
decision, not a Brain default.

## 6. In-process linking vs spawned worker

| | Spawned `symdesk mcp` (recommended) | In-process |
|---|---|---|
| Code touched | gateway alias table, policy universe, evaluator rule, rename table | extract `crates/symdesk-cli/src/mcp*` (private `call_tool`, `serve_io`; the module is `pub(crate)` inside a bin crate, `mcp.rs:1-300`) into a library; implement `GatewayBackend` for it; link `symdesk-index`, `-render`, `-ingest`, `-protocol` (axum/hyper), PDF stack into `symbrain` |
| Frozen risk | none (child is byte-identical) | high: Desktop's tool dispatch is byte-pinned by 6 replays and the 57-tool surface count; any refactor must keep them green |
| Isolation | separate process, 30 s/`call_timeout`, restart policy, crash containment (`panic="abort"` of Desktop would not kill the gateway) | handler panic/abort kills the gateway; long calls block gateway threads |
| Binary | `symbrain` stays small; `symdesk` must be next to it or in `~/.symaira/bin` (§8) | one fat binary; `symdesk-service` + Brain memory linking would also need K2 first |
| Latency | one extra process start per session | none |

Reconsider in-process only if measurement shows spawn latency or the extra process is a
real product problem; the contract itself says a process boundary may remain where it
serves "crash isolation" (§10 "Delivery model").

## 7. Guard placement

`symbrain-gateway` has no dependency on `symbrain-guard-core`/`symguard-cli`
(`symbrain-gateway/Cargo.toml` deps: audit, broker, catalog, core, memory, mcp,
patterns, policy, skills, harness, activity, usage). Guard is reachable as the CLI
group `symbrain guard …` (`lib.rs:124`) and as a proxy in front of any MCP server
(`brain/guard/AGENTS.md`: "Position: in the data path (proxy)", "Scope: any MCP server,
any client"). The Brain/Guard table in `brain/AGENTS.md` (Brain = what may be *seen*,
Guard = whether this *call* may happen) is therefore preserved by construction: document
tools become visible through the gateway and are policed per call by Guard exactly like
any other tool. Nothing in K3 may add a Guard crate to the gateway; if a guard
classification for document tools is wanted (write-class tools → "ask"), it is a Guard
policy file keyed on tool names + `readOnlyHint`, delivered with the profile templates.

`brain/AGENTS.md:~30-36` still says "Symbrain is explicitly **not** a generic MCP hub or
aggregator … Other tools (`symdesk`, `symbrowse`, …) are bound directly to the harness by
the user unless a profile declares them." That sentence predates contract §10 and should
be amended when K3 lands (this package does not edit `AGENTS.md`).

## 8. Managed manifest and package R4

`brain/rust/symbrain-managed/assets/manifest.json` lists four "cores": `symvault`
v0.24.1, `symcockpit` 0.12.1, **`symdesk` v0.13.2** (repo `danieljustus/symaira-desktop`,
asset prefix `symaira-desktop`, cosign) and **`symbrowse` v0.16.0** (repo
`danieljustus/symaira-brain`, `optional: true`). They are installed by `symbrain setup`
and checked by `symbrain doctor` (README.md:465); the gateway never consumes `symdesk`
from it today (`build_backends` has no `symdesk` entry). Mirrors of the manifest are
sealed: `rust/symbrain-cli/tests/fixtures/managed_manifest.json` (group
`managed-manifest-testdata`, a byte copy of the Go manifest), 
`rust/symbrain-managed/tests/fixtures/oracle_expectations.json` (group `managed-oracle`),
`rust_differential_go.{darwin,linux}.json` (paths `home/.symaira/bin/symdesk[.provenance.json]`),
tests `setup_fix_native.rs:23`, `setup_modules_deprecation.rs:27`,
`scripts/rust-differential.py:601-603`.

Interaction with K1–K4:

* K3 (spawned worker) makes `symdesk` a **bundled sibling** exactly like `symbrowse|
  symoperate|symscope` (`locate.rs:14`): add `symdesk` there and drop it from the managed
  download list. That is package **R4**: remove `symdesk` (and, once Browse is bundled,
  `symbrowse`) from `manifest.json` **and** re-seal `managed_manifest.json` and
  `oracle_expectations.json` — a deliberate, logged `make -C brain oracle-freeze-seal`
  run (`brain/scripts/oracle-freeze/README.md` "Re-recording"), then
  `make -C brain managed-oracle-check oracle-freeze-check rust-check parity-smoke
  init-differential`. The `rust_differential` transcripts that mention the managed
  `symdesk` path must be reviewed in the same commit.
* K1/K2/K4 do not touch the manifest. Order constraint: **R4 must not land before the
  unified release exists** (the `symbrowse` entry pins sha256 of a *published* release,
  `manifest-drift.yml`; inventory risk 8), and before K3 ships the `desk` worker lookup
  next to `symbrain`, otherwise a user who lost the managed download has no `symdesk`.
  R4 has landed (`adac36fa7`, before P7): `symdesk` is no longer in `manifest.json` and is a bundled sibling worker (`BUNDLED_WORKERS` in `locate.rs`).

## 9. Frozen-catalog constraints, summarised

| Side | Constraint | Consequence |
|---|---|---|
| Desktop | tools/list bytes (29/57), counts in `provenance.json` and `frozen-contract.json`, MCP additions declared in `tools-additions.json` (8 room tools; the 29/57 catalogs unchanged) | no Desktop MCP change in K3; gateway adapts |
| Brain | `policy/catalog/gateway/mcp/cli/init` oracles are sealed; none contains alias `desk` | adding `SERVER_DESK`, a universe and an evaluator arm is additive; tests for it go into **new** files/registry groups, not into sealed fixtures |
| Brain | `CORE_SERVER_ALIASES` is `[&str; 7]` since P7 (`desk` appended), used for canonical alias order (`profile/mod.rs:42-61`) | `profile show` / `init` bytes verified unchanged (default profiles do not name `desk`) |
| Both | `initialize`/`serverInfo` of the gateway is sealed (`gateway_cases.json`) | desk tools appear only in `tools/list`; no change to `initialize` |

## 10. Verification plan for the K3 slices

1. Smoke: `symbrain mcp --profile-file <desk-foreign-profile>` + a scripted
   `initialize`/`tools/list`/`tools/call desk_status` against a temp vault (first real
   proof of the handshake, §4(e)).
2. Unit: universe derived from `tools-read-write.json`; rename-table-only divergence;
   `--allow-write` only for write-class allowlists; `desk_related` rule; collision with a
   fake vault child.
3. Gates: `make -C brain policy-oracle-check catalog-oracle-check gateway-oracle-check
   mcp-oracle-check broker-oracle-check cli-oracle-check rust-check`; Desktop `make
   port-contract` (must be untouched).
