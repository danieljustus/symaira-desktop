# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
This file is maintained as part of the release flow: before each release,
the [Unreleased] section is moved into a dated version section.

## [Unreleased]

### Added
- `symbrain-memory`: `http::Server::require_status_authentication` lets an embedding server make `GET /api/status`
  an authenticated route (the owner's own 401 without a valid bearer). Off by default: `symbrain memory serve`
  keeps its public status route, as recorded.
- `symbrain-memory`: `Store::entity_by_name`, `Store::ensure_entity` (idempotent, writes the
  `entity_create` audit row) and `Store::relate_named`, which resolves the ids already stored
  (CLI UUIDs, sync ids, aliases) instead of deriving hash ids. `Store::relate` is unchanged.
  Both writers take the SQLite writer lock up front (IMMEDIATE), so a concurrent process is
  waited for instead of failing with `database is locked`. `relate_named` is strict: a missing
  endpoint is `RelateError::EndpointNotFound` (naming `from` or `to`) and nothing is created;
  call `ensure_entity` first. It returns the stored (canonical) names.
- `symbrain-core`: `paths::resolve_memory_db_path` and `memory_config` expose the memory
  database resolution (`--db`, configured `database.path`, `SYMBRAIN_MEMORY_DB_PATH`, data
  directory) to embedders; `symbrain memory` delegates to it without a behaviour change.
  `resolve_memory_db_path` keeps the CLI behaviour (config read once per process);
  `resolve_memory_db_path_uncached` reloads the config on every call for long-lived embedders
  (`symdesk serve`) and in-process tests.

### Changed
- `SymBrainClient` (the Swift client of the app) now searches `~/.symaira/bin` as the
  absolute folder it means (it was probed as a folder named `~` under the working
  directory) and ignores empty and relative `PATH` entries and relative install
  folders. The app validates the CLI path override: an absolute path (a leading `~/`
  is expanded) to an executable file, otherwise it finds nothing instead of
  resolving against the working directory.
- The Overview, Memory, Skills and Activity pages, the module sheets and the shared
  page helpers moved to the Desktop app's Agents area (`Sources/SymDeskApp/Agents/`);
  this app compiles them from there until it is removed. `FlowLayout` is now
  `BadgeFlowLayout`, `CommandLineView` is now `CopyableCommandView`, and the status
  line shows "CLI not responding" for a `symbrain version` that does not answer
  within 10 s (the process is killed). Until this app is removed (A5) the moved
  copy still says Desktop things here: the Overview footer names the CLI for harness
  changes, and "Initialize Agents" is offered, although this app still has its own
  Harnesses page (review M3).
- The managed manifest no longer lists `symdesk` and `symbrowse`: both ship in
  the same release as `symbrain`, so `symbrain setup` and `doctor --fix` never
  download them (the manifest keeps `symvault` and `symcockpit`). Lookup of
  `symbrowse`, `symoperate`, `symscope` and `symdesk` is now: next to the
  running `symbrain`, then `PATH`, then `~/.symaira/bin` (a worker built with
  `setup --from-source` stays preferred while its provenance sidecar still
  matches the binary; empty and relative `PATH` entries are skipped).
- `symbrain doctor` lists leftover managed copies of `symdesk`/`symbrowse` as
  `superseded managed copies` (JSON `superseded_cores`) with the winning copy and
  the exact `rm -f` command; `symbrain setup` and `symbrain doctor --fix` print
  one note per leftover copy. Nothing is deleted automatically (#1079, #1080).
- `rusqlite` is pinned to `=0.41.1` (was 0.42.0; `libsqlite3-sys` 0.40.0 -> 0.39.1) to match
  the CoreKit `symaira-core-sqlite` pin so Brain and Desktop can share one dependency graph.
  The bundled SQLite stays 3.54.1; no source changes were needed. Supersedes Dependabot #1087
  (rusqlite 0.43).

## [v0.16.1] - 2026-11-17

### Fixed
- `symbrain setup` installs the Rust `symbrowse` v0.16.0 archives (cosign
  verified), which carry the Chrome `open`/`read`, Chrome launch switch and
  `symbrowse upgrade` fixes of v0.16.0 (#780).
- `symbrain setup` failed for symcockpit 0.12.1: its archive starts with a
  `./` root directory entry, which the extractor rejected as an unsafe path.
  The archive root directory is now skipped; parent traversal, absolute and
  link entries are still rejected.

## [v0.16.0] - 2026-11-17

### Fixed
- Browse: the Chrome launcher passes the privacy switches of the Go launcher
  (`disable-component-update`, `disable-domain-reliability`,
  `disable-features=OptimizationHints,MediaRouter`, `no-default-browser-check`),
  `--disable-webrtc` while a domain allowlist is active, and `--no-sandbox`
  and `--disable-gpu` when it runs as root (`--disable-dev-shm-usage` is always
  set). A failed launch is retried up to three times. Previously the extra
  switches were passed with doubled dashes and Chrome ignored them (#779).
- Browse: `symbrowse open` and `goto` in Chrome mode answered only at the
  25 s operation timeout. The daemon sent `Page.navigate` through
  chromiumoxide, which held the response for its own lifecycle watcher; it now
  dispatches over a direct CDP session and polls the document like Go (#780).
- Browse: `read` in Chrome, Safari and Firefox mode returned the page text
  where the CLI renders Go's `{html, title, url}`, so the rendered document was
  empty. All three engines return the Go shape again; Firefox `read` no longer
  requires a URL (#780).
- `symbrain setup` installs the Rust `symbrowse` v0.15.0 archives from the
  symaira-brain release instead of the retired standalone v0.8.0 (#780). The
  Browse fixes in this release ship in the v0.16.0 `symbrowse` archives; the
  managed pin moves to them once they are published.
- Browse: `symbrowse upgrade` works again. It queried the retired
  symaira-browse repository, and on macOS every check failed anyway because
  the client demanded TLS 1.3, which native-tls there cannot negotiate (the
  floor is now TLS 1.2 on macOS, 1.3 elsewhere). It now reads the
  symaira-brain release, picks the `symbrowse_<version>_<os>_<arch>.tar.gz`
  archive (not the `symbrain` one or a signature file), verifies it against
  `checksums.txt` and installs the extracted binary instead of the archive.
  Installs under `~/.symaira/bin` are left to `symbrain setup` (#780).

### Changed
- Browse contract rows FETCH-001 (random domain and non-honest fetch presets,
  which depended on the retired impersonation transport) and ENG-002 (exact
  Chrome argv) are accepted differences (#779).
- Browse release rows REL-001 to REL-004 are at parity with the v0.15.0
  release; REL-006 (Go/Rust selection) and PERF-002 are accepted differences
  after the Go removal. The Chrome native E2E workflow now also runs the CLI
  flow test and records PERF measurements with `port/bench/chrome_flow.py`
  (#780).

## [v0.15.0] - 2026-11-16

### Added
- `symbrain skills validate --targets` checks each enabled target's rendered
  bundle against recorded harness delivery limits (Hermes `skill_view` budget
  and 60-character trigger window, nested `SKILL.md`, Codex shell-read size)
  and reports advisory warnings. `symbrain skills doctor --catalog
  [--context-window N]` adds a read-only per-target section with the skill
  count and description size against the listing budget, same-named skills
  across roots and lookalike descriptions. Default output of both commands is
  unchanged (#1064, #1065).
- Browse: Safari is advertised on macOS after its native gate passed; Linux
  stays unadvertised and an explicit Safari request never falls back to
  another engine.
- Releases now ship the Rust `symbrowse` archives, and a manual iOS
  TestFlight workflow builds and uploads the iOS companion (#1062).
- `.github/SECURITY.md` defines the vulnerability-report scope per shipped
  module (gateway, Browse, Operate) and the explicit non-goals (#1073).

### Changed
- Skills: rendered `SKILL.md` frontmatter keeps the single-quoted style for
  number-like strings (`version: '2'`) instead of the double quotes the
  retired Go renderer wrote (`version: "2"`). Both are the same YAML value,
  but render bytes, `output_digest` and install `source_hash` differ from the
  last Go render. Documented in `docs/adr/skills-yaml-scalar-quoting-835.md`
  (#835).
- Browse: 15 more contract rows (CLI, output, config and fetch) reach parity
  with the frozen Go implementation; the Rust CLI, config and human output
  were aligned where the recorded corpus differed (#779).
- `symbrain setup` installs symvault v0.24.1, symcockpit 0.12.1 and symdesk
  v0.13.2. These releases no longer publish Windows or macOS Intel archives,
  which are unsupported since the 2026-10-29 platform scope change (#1077).

### Fixed
- Skills install into a configured skills root that is itself a symlink
  (for example `~/.claude/skills`) instead of failing with `ENOTDIR`; links
  below the root are still rejected (#1066).
- `symvault://` credential references resolve again: the usage resolver
  passed `--print` after the `--` separator, which symvault rejected.
- GUI: Vault intake results decode when `symvault intake --json` omits empty
  `duplicates` or `suggestions` lists (#1067).
- Browse: the Chrome oracle replay runs `engine.info` after the recorded
  scenario and the journal omits the URL of a blank page, matching the Go
  entry shape (#1063). State names reject C1 control characters (#1061). The
  static fetch User-Agent links to a contact page that exists (#1072).
- Dependencies: symaira-corekit 0.23.0 for the macOS app, Operate and Scope
  and `symaira-core-llm` v0.23.0, rusqlite 0.42.0, and the h2 0.4.20,
  rand 0.10.4, brotli 9.1.3 and zip 9.6.0 updates.

## [v0.14.0] - 2026-11-13

### Added
- `symbrain mcp` honours the global `audit.enabled` setting and
  `SYMBRAIN_AUDIT_ENABLED`: audit logging needs both the profile and the global
  setting. The global value is validated before any child server starts, and an
  invalid value exits 2 even when audit is otherwise off. Disabled memory and
  audit cores create no startup state; nothing writes history automatically.
  See `docs/adr/startup-state-opt-in-834.md` (#834, #1002).
- Browse: Rust-only replays of the sealed Go daemon recordings
  (`daemon_registry_replay.py`, `daemon_process_replay.py`) run in the native
  daemon workflow on Linux and macOS and fail on any changed, missing or
  unregistered recording. RUST-006, RUST-007, RUST-008 and RUST-009 of the
  Browse port are complete (#772, #774).

### Fixed
- `symbrain skills validate` no longer reports `harness_coupling` for targets
  that `symskills.toml` disables, and only names harnesses that still render
  the text. Inline code spans and URLs (for example `~/.hermes/...` paths or a
  repository name) no longer count as harness mentions. `--strict --json`
  exits non-zero for warnings-only input, the same as `--strict` (#1056,
  #1057).
- Skills: a copy-mode install with a render root keeps the rendered tree, so
  the install marker no longer points at a deleted temporary directory (#859).
  Status labels a render as linked when two path spellings name the same
  directory, such as `/var` and `/private/var` on macOS (#832).
- Browse daemon and CLI, found by the sealed recording replays: non-UTF-8
  session arguments are quoted as `\xNN` instead of being replaced, `state
  clean --output yaml` prints `removed: []` instead of `removed: null`, the
  daemon rejects a JSON array or scalar as a request frame, and a
  whitespace-only `cmd` is treated as a command name like in the Go daemon.
- Dependencies: rustix 1.1.6 for RUSTSEC-2026-0486 (xattr functions marked
  unwritten bytes as initialized), with the pinned CoreKit moved to v0.22.0.
  Browse moves to rand 0.10, brotli 9, yaml-rust2 0.13 and async-tungstenite
  0.35, plus the zip 9.4.2 and toml 1.2.1 updates.

## [v0.13.2] - 2026-11-10

### Added
- `symbrain harness list` now ends with a read-only Hermes entry (`read_only`
  in `--json`): `$HERMES_HOME` (default `~/.hermes`) `config.yaml` plus every
  `profiles/*/config.yaml`, MCP servers redacted. `symbrain doctor` honours
  `HERMES_HOME`, checks the profile configs (`hermes_profiles`) and reports a
  paused first-run backup (`pending_backups`: the `.<app>-resume.partial` tree
  and how to finish it). Hermes install/uninstall stay unsupported. Accepted
  divergences from the frozen Go output, no fixture re-seal:
  `scripts/harness_list_contract.py` and `scripts/doctor_harness_contract.py`
  (#1024).
- `symbrain skills uninstall <skill> [--target all|a,b] [--scope] [--dry-run]`
  removes the managed install on every selected target, reports one result per
  target and removes the generated `rendered/<target>/<skill>` copy, so the
  retired `symskills uninstall` is no longer needed (#1015).
- `symbrain skills install|status|sync` report `source-dirty` (a `warnings`
  field in `--json`, a stderr line in text) when the library skill's own git
  repository has uncommitted changes; `install --require-clean` refuses such a
  source. Clean sources produce the same output as before (#1013).
- `symbrain usage` names the local account behind a Claude or Codex row when
  more than one login exists or the credential's owner is ambiguous
  (`accounts` with a stable non-secret label and `used` / `not_read` /
  `candidate` / `unattributed` state). Discovery is read-only (Claude Code CLI
  and Desktop account ids, Codex `auth.json`), accounts are never merged, and
  single-login reports are unchanged (#1000).
- Copilot seats billed to an organization show the organization's month-to-date
  Copilot credits from `GET /user/orgs` and
  `GET /orgs/{org}/settings/billing/usage/summary`. A 403 (not owner or billing
  manager), no organization or an outage is reported in `org_billing` and does
  not fail the report; no cost is computed (#1001).
- Browse: the fetch value gate is recorded on a quiet host (p95 1.29 to 3.01 ms
  against the 6.48 ms ceiling); the audit journal write stays synchronous
  (#773).

### Fixed
- `symbrain doctor` detects Hermes read-only through `~/.hermes/config.yaml`
  (`mcp_servers.symbrain`, including the single-dash `-profile` form), so the
  Hermes profile counts as bound. Harnesses without an MCP config path print
  `unsupported (no MCP config path)` instead of `config not found: ` with an
  empty path. Managed cores whose installed version differs from the pin show
  `!` with a `symbrain setup --fix` hint (`mismatch` in `--json`). Accepted
  divergence from the frozen Go doctor output: `scripts/doctor_harness_contract.py`.
  (#1021; `harness list` and the profile configs followed in #1024.)
- The first-run state backup now converges across short CLI commands. A copy
  cancelled at command exit keeps its single `.<app>-resume.partial` tree, and
  the next run reuses every file whose size and mtime still match the source
  (re-hashing it) and copies only the rest, so `symbrain version`, `doctor` and
  `memory ...` no longer restart a 300 MB copy each time. The manifest is still
  verified before the marker is written (#1020).
- `browse/docs/engines.md` and `browse/docs/output-schema.md` no longer link to
  removed Go sources; every claim now points to the Rust crates, tests and
  `cargo test` commands under `browse/` (#1016).
- Usage: documented the Kimi credential walk (accepted `symvault://` key
  references, expired CLI login handled without refresh or writes) and why an
  unresolved key reference stays hidden next to a CLI token (sealed oracle). Refs #931.
- Usage: documented why Antigravity has no read-only quota source while the app
  is closed (stale undocumented protobuf cache, OAuth token out of scope) and
  pinned the "not running" behaviour with a no-HTTP fixture test (#934).
- `symbrain skills status` no longer aborts the whole scan when one install
  path has a non-directory parent (`ENOTDIR`); that path is reported and the
  scan continues (#1022).
- `symbrain doctor` detects a stale provenance sidecar after an out-of-band
  binary upgrade (#1027).
- Browse: `open` succeeds again on an empty-body HTTP error page. Chrome 156
  reports it as `net::ERR_HTTP_RESPONSE_CODE_FAILURE` (Chrome 155 used
  `net::ERR_ABORTED`); both are server responses, while real network failures
  stay a typed `operation_failed`. The production-daemon Chrome suite counts
  every parity case and runs natively on macOS and Linux (#776).
- Dependencies: sha2 0.11, hmac 0.13, signal-hook 0.4, html5ever 0.40 and the
  November minor/patch updates. Digests are encoded through one hex helper with
  byte-identical output. serde_json stays at 1.0.151 until the pinned CoreKit
  releases its exact pin.
- Tests: the skills oracle walk tolerates files that vanish mid-scan (#1023),
  the operate MCP server test expects all 28 tools (#1028), the memory sync
  replay masks only the URL form of its server port (a bare port string also
  matched digits inside hashes), the memory serve raw-request helper stops
  writing once a reply starts and reports each retry's cause (#1046), and the Browse daemon tests inject their state
  key instead of probing the host `symvault` and Keychain (#1030).
- Security: the six real CodeQL findings from the first Rust analysis are
  fixed; test-only alerts are dismissed with a justification (#1026).

## [v0.13.1] - 2026-11-09

### Changed
- macOS app rebuilt on the symaira-appkit 0.18.1 workspace: `SymairaWorkspace`
  shell with seven destinations (Overview, Harnesses, Profiles, Memory, Skills,
  Credentials, Activity), shared page, state and sheet scaffolds, a persistent
  CLI status in the sidebar, light and dark appearance with a picker in
  Settings, and ⌘R/⌘N page commands. Sync moved onto Harnesses, the per-core
  broker activity tabs became one filterable Activity page, and Operate and
  Scope open as detail sheets from the Overview. A changed CLI path now reloads
  the pages instead of requiring a relaunch.
- iOS companion restyled with the shared page and form components, Symaira tab
  icons and system appearance.

### Fixed
- `symbrain mcp` opens the same memory store and skills library as the CLI.
  The gateway used hardcoded `symbrain/{memory,skills}` paths, created an empty
  memory directory next to a legacy `symmemory` store, and from then on every
  harness, the CLI and the app saw an empty store. An empty current directory
  no longer shadows a legacy store that holds data, and `doctor` inspects the
  store the commands open (#1017).
- The vault child always runs in stdio mode. Without `--vault-agent` the
  gateway passed `--allow-locked` without `--stdio`, which symvault rejects, so
  vault tools were missing. The documented default agent `claude-code` now
  applies, and `doctor` probes the same argv as the gateway (#1018).
- A retained audit log that fails chain verification (Go-era logs restarted
  the chain in every process) no longer turns auditing off. It is kept as
  `<profile>.jsonl.unverified-<utc>`, a new chain starts and the event is
  recorded as a degradation (#1019).

## [v0.13.0] - 2026-11-09

Breaking: the Go implementation is removed and `symbrain` is Rust-only (see
Removed). Release archives and the Homebrew formula contain only the Rust
`symbrain` binary.

### Added
- macOS app: Settings scene (⌘,) and window navigation commands through the
  shared Symaira helpers; the app now builds on symaira-appkit 0.18.1 with its
  typography roles and shared icons (#985).
- Browse: Go-free replay of the sealed Go state-key recording against the Rust
  daemon, run on Linux and macOS in the native daemon workflow (#772).
- Browse: the Chrome and Safari fixture checks verify the sealed Go recordings
  instead of the removed Go sources (#776), and a native Firefox BiDi gate runs
  on Linux and macOS (#777).

### Removed
- **Memory Web Console and Memory TUI retired (#763).** `symbrain memory serve`
  no longer serves the embedded browser console: `/`, `/style.css` and `/app.js`
  answer `404`, and the JSON API (`/api/*`, including `/api/sync/*`) is
  unchanged. The legacy Memory TUI was never reachable from the `symbrain`
  command tree; `memory tui`, `ui`, `web` and `dashboard` stay unknown-command
  usage errors (exit 2). Browse and manage memories in the native macOS app or
  with `symbrain memory list|search|get`.
- **Go implementation removed; symbrain is Rust-only.** The Go sources
  (`cmd/`, `internal/`, `guard/cmd`, `guard/internal`, `browse/cmd`,
  `browse/internal`), `go.mod`/`go.sum`, GoReleaser, the Go CI jobs and the
  live Go-oracle differential harnesses are gone. The Rust CLI no longer looks
  for a `symbrain-go` fallback (`SYMBRAIN_GO_BINARY` is ignored); every command
  is native. Release archives contain only `symbrain` and the documentation,
  and the Homebrew formula installs only `symbrain`. There is no rollback to
  the Go releases. The Go behavior stays pinned by 521 sealed, replayed
  fixtures (`scripts/oracle-freeze`). Paired release-binary measurements on
  macOS arm64 (60 alternating runs per workload): median RSS 40–65% lower,
  p95 latency at most 3.4% higher on one workload and lower on the others.
- Browse: the public Go `formflow` package (in-process web-form automation
  API) is removed with the Go sources. No repository imported it and its Go
  module path no longer resolves; `browse/docs/form-automation-contract.md` is
  kept as the contract for a future Rust port.
- `symbrain setup --from-source --modules browse` builds the Rust
  `symbrowse-cli` with Cargo instead of `go build`; no Go toolchain is needed.
- Browse: the `compat` transport (Go/AzureTLS sidecar) is retired. The Rust
  `symbrowse-compat` sidecar client and the daemon's `compat` fetch path are
  removed, and the `compat-sidecar` and `fetch-fingerprints` harness suites
  are retired; contract rows FETCH-002 and FETCH-011 become accepted
  differences. Selecting `compat` via `mode` in `config.toml`,
  `SYMBROWSE_MODE` or `--mode` now returns the typed `transport_retired`
  error (`config` error code, exit status 9) instead of starting a sidecar;
  it is never mapped to `static` or `browser`. The `static` and `browser`
  modes are unchanged. Migration: drop `mode = "compat"` or choose `static`
  or `browser`. The Go sidecar sources remain until the Go removal.

### Changed
- `symbrain memory sync` is now a full-fidelity replica (#855): embeddings,
  `valid_from`/`valid_to`/`superseded_by`, entities, relations, memory-entity
  links and evidence spans travel in plain and encrypted-relay mode. A partial
  payload without a vector no longer replaces a valid stored embedding, and
  equal-timestamp lifecycle edits converge deterministically with an audit
  entry. The additive wire members are described in `MEMORY-SYNC-MIGRATION.md`;
  Go-era peers keep working on the memory-row subset.
- `symbrain memory serve` now defaults to port 48787 instead of 8787, which
  Readarr (the *arr stack) uses; on macOS both could bind 8787 at once and
  silently split `127.0.0.1` and `localhost` traffic. The server also refuses
  to start when another process already serves the port on `[::1]` or the
  wildcard address. Pass `--port 8787` to keep the old port and update tunnel
  and `--remote` URLs accordingly (#996).

### Security
- Confine versioned skill archive extraction to its destination root, including
  writes through pre-existing symlinks (#686).

### Fixed
- Browse: the Firefox adapter drives its own tab; Firefox 159 rejected script
  evaluation in the first browsing context of a new profile (#777).
- Build the macOS GUI release with Xcode 26 so Icon Composer assets compile
  (#683).
- Allow an existing release tag to resume GUI and Homebrew publication without
  republishing CLI archives, and authenticate the release lookup (#684, #685).

## [v0.12.0] - 2026-09-24

### Added
- Native Rust parity slices behind frozen Go oracles: secret-reference
  resolution (SEC-001), guard decision/grant/audit-chain bytes (SEC-002),
  guard doctor (5 of 7 oracle cases), the skillsrunner, and native skills
  execution in `sync` instead of deferring to Go (#652, #650, #639, #644,
  #647, #636, #628, #611).
- Browse, Operate and Scope are now buildable, replaceable Brain modules
  with a consolidated lifecycle (#592).
- Reviewed native vault approval management plus a discoverable approval
  passthrough from Brain (#588, #590).
- Sequence-repetition detector slice in the guard scanner (#533).
- Native SymScope MCP listing and native scope capability inventory (#663,
  #670).
- Native managed Browse mode scaffolding and native managed Browse session
  execution (#666, #669).
- Native Guard doctor oracle diagnostics completed across target platforms
  (#677, #674).

### Changed
- Installed skills are linked at the render directory so the native layout
  matches the Go implementation (#646).
- Configuration edits are previewable and recoverable (#585).
- Runtime Go dependencies refreshed via the go-minor-patch group (#609).
- Go module and Rust crate dependency groups bumped (#675, #676).

### Fixed
- The managed symvault helper is a compiled binary instead of a fake shell
  script (#656).
- Source setup and lifecycle fallback restored for modules (#593).
- Safe vault CLI error classification (#583).
- rustls bumped past a security advisory (#600).
- Batch fmt-check paths for release gofmt (#607, #608).
- Post-merge flake in managed-core Fix mismatch selection (#595).
- Guard scanner matches invalid UTF-8 args across all scanner actions (#662).
- Managed tool installation works on native Windows (#664).
- Native skills capability roots are recognized on Windows (#665, #672).
- Windows CI: GitHub diff harness and Go toolchain cache repair hardening
  (#668, #671).

### Security
- SEC-001 secret-reference freezing and SEC-002 guard-chain parity landed
  natively, proven byte-comparison-first against the Go oracle (#652, #650).

## [v0.11.0] - 2026-09-03

### Added
- `symbrain` now manages `symdesk` as a third managed core alongside
  `symvault` and `symcockpit`: pinned, verified and installed by `symbrain
  setup` the same way, with `symbrain doctor` reporting its version and
  origin.
- A scheduled workflow detects when a managed core's pinned version falls
  behind its repo's latest GitHub release, so a stale pin is caught
  automatically instead of only by reading the manifest.
- `symbrain doctor` reports cross-core link health, not just per-binary
  presence: whether the credential store is reachable and its lock state,
  whether a configured secret reference actually resolves end to end, and
  whether every profile on disk is bound to at least one harness.
- `symbrain doctor` also flags a foreign (non-core) server configured with
  `access = "read"` and no `tools_read` override — a shape that typically
  exposes nothing, since most upstream MCP servers don't set the
  `readOnlyHint` annotation that classification otherwise falls back to.
  The gateway itself now explains an empty resulting exposure instead of
  silently returning an empty tool list.
- `symbrain init` ships a third example profile, `foreign-read-only.toml`,
  showing the `tools_read` fallback pattern for a read-only foreign server.
- `symbrain memory serve` runs the memory HTTP API as a standalone process.
- `symbrain usage` reads Claude's OAuth token from the macOS Keychain.
- Managed-core installs (`symvault`, `symcockpit`) verify a cosign signature
  and pinned per-asset checksums independently of the fetched
  `checksums.txt`.

### Changed
- `symvault` and `symcockpit`'s pinned versions were refreshed (`v0.15.3` →
  `v0.21.1`, `0.4.0` → `0.5.3`) — the managed directory is checked before
  `PATH`, so the stale pins were silently holding back fixes in the
  credential store even after a newer install was available elsewhere.
- AI usage provider fetches (Codex, Copilot, Claude) run in parallel with
  per-provider timeouts instead of serially.
- Memory and skills in-process tool calls are now audited the same way
  external MCP server calls are.
- The audit package's four overlapping tail-reading implementations were
  consolidated into one.
- The memory and skills XDG path conventions were unified.

### Fixed
- `bump-core.yml` computes per-asset checksums independently by downloading
  and hashing each release archive, instead of writing a single scalar hash
  of `checksums.txt` into a field the manifest requires to be a per-asset
  map — the previous form broke `LoadManifest()`'s JSON parsing outright.
- The managed-core installer's checksum asset name, Windows archive
  extension, and version-pin resolution (`latest` alias vs. the manifest's
  pinned tag) were corrected against symaira-vault's real published
  releases.
- Stale CLI help text and hints left over from the memory/skills core
  absorption were corrected.
- Usage parsing was updated for the Codex and Copilot payload shapes as
  they exist today.

## [v0.10.0] - 2026-09-01

### Added
- `symbrain memory set|delete|rules|query-log` — the embedded memory store is
  now fully operable from the CLI; `set` goes through the same governed write
  path (embedding, PII redaction, conflict detection, kind/staging) the MCP
  gateway uses.
- `symbrain skills list|status|targets|log|sync|doctor` — a CLI surface over
  the embedded skill library, replacing the archived `symskills` binary.

### Changed
- The `gemini` harness is now `antigravity`. The Gemini CLI is retired; only
  the Antigravity app and its `agy` CLI remain, so the registry entry moved
  from `~/.gemini/settings.json` to Antigravity's own global MCP config at
  `~/.gemini/config/mcp_config.json` and gained the skill target it was
  missing. `--harness gemini` is no longer a valid value.
- Antigravity's global skill root is `~/.gemini/config/skills`, the shared
  config directory the app and the `agy` CLI actually read. Skills were
  previously installed into `~/.gemini/antigravity-cli/skills`, a per-client
  state directory Antigravity never reads, so they were rendered and linked
  but never picked up.
- The macOS and iOS apps no longer treat memory and skills as separate tools:
  both screens drive `symbrain memory` / `symbrain skills` instead of the
  standalone `symmemory` / `symskills` binaries, the per-module version badges
  are gone, and a Settings binary-path override now reaches those screens too.
  The sidebar groups them as built-in cores; only the vault stays external.
- The Harnesses screen derives its list from `symbrain doctor` instead of a
  hardcoded array that had drifted from the registry (it still named
  `gemini` and never showed `antigravity`). Harnesses that support no MCP
  install at all are filtered out rather than shown as "Not Installed", and
  an unreadable or absent config is now labelled as such. The Dashboard
  lists every harness, so there the same harnesses are labelled "No MCP
  Config" rather than filtered out.

### Fixed
- An empty harness config file is treated as an empty JSON object instead of
  a parse error. Antigravity ships an empty `mcp_config.json` and `agy mcp
  list` reads it as "no MCP servers configured"; symbrain refused to edit it,
  which blocked installing into a fresh Antigravity setup. Non-empty content
  still has to parse.
- `TestRun_StubSubcommandsExitOK` ran a real, unsandboxed `symbrain sync`
  against the developer's `$HOME`, so an unmanaged skill in any harness skill
  root failed a test about command dispatch. It now runs in a sandboxed home
  and project directory.

## Guard (absorbed module)

The `symguard` security gateway was absorbed into this repository on
2026-08-21 (repo consolidation step 7) and dissolved into the root module on
2026-08-27 (ADR 0001, D6) — the standalone binary is retired, the command set
lives under `symbrain guard`. Its release history up to that point:

### [v0.4.1] - 2026-08-18

#### Added
- Extract shared `config.DataDir()` helper for XDG data-dir resolution (#144)
- Doctor edge-branch tests: permission denied, valid anchor, spawn allowlist, malformed mcp.json (#144)
- `symguard doctor` reports real config/policy/audit state and exits non-zero on issues (#133)

#### Fixed
- Stop doctor from flagging a missing audit anchor as an issue (#141)
- Propagate `symguard decide` exit code through the CLI router (#129)

#### Changed
- Bump `github.com/danieljustus/symaira-corekit` (#135)
- Bump zizmorcore/zizmor-action from 0.6.1 to 0.6.2 (#127)
- Bump github/codeql-action/* from 4.37.4 to 4.37.5 (#124, #125, #126)

#### Docs
- Regenerate AGENTS.md project-structure section (#140)
- Add pipeline diagram to README (#134)
- Stop enumerating internal packages in the status section (#128)

### [v0.4.0] - 2026-08-07

#### Added
- Policy engine: deny/allow/require rule buckets with a fail-closed decision contract and rule tracing (#98)
- `symguard scan`: discover MCP servers across supported AI clients, with findings reporting (#99)
- Persisted `Proposal` type for durable policy-change requests (#102)
- Enumerable, scoped, revocable grant store, exposed as `symguard grants list|revoke` (#103)
- Deny-by-default spawn allowlist for stdio MCP server launches (#104)
- Short-lived purpose-bound capability tokens for headless callers (#105)
- Sequence-aware policy rule to detect agent loops, opt-in via `[sequence]` (#106)
- `symguard decide`: external classifier decision interface over JSON stdin/stdout (#107)
- Bounded update check, skipped on machine-facing commands (#116)

#### Fixed
- Add `open-pull-requests-limit` to the dependabot configuration (#80)
- Set an explicit 7-day cooldown for dependabot updates (#100)
- Match `command_contains` rules with `strings.Contains` instead of exact substring equality (#109)

#### Changed
- Ignore local review artifacts and tool state; add issue contact links (#110, #119)

#### Tests
- Cover the `doctor` output surface (#117)
- Cover `grant.NewID` and `capability.LoadKey` fail-closed paths (#118)

#### Docs
- Add community files, dependabot, and README improvements (#74)
- Design capability probing and sandbox confinement for the MCP proxy (#101)
- Document the Room/Guard boundary in AGENTS.md (#108)

#### Deps
- Bump `symaira-corekit` (#82)
- Bump third-party GitHub Actions and codeql-action versions (#75, #76, #77, #78, #79, #83, #84, #85)

### [v0.3.0] - 2026-07-31

#### Added
- versionkit handshake for GUI detection (#73)

#### Changed
- Harden GitHub Actions workflows (#70)

### [v0.2.1] - 2026-07-31

#### Fixed
- Repair CI workflow permissions and release signing (#68)
- Use cosign v3 `--bundle` flag for GoReleaser signing (#69)

#### Changed
- Harden GitHub Actions workflows (#70)

### [v0.2.0] - 2026-07-30

#### Added
- Marginal-capability risk capping in the policy engine (#64, #38)
- Default output format from TTY detection, not from the flag alone (#63)
- Reporter interface with table and JSON implementations (#62)
- Versioned rule catalog with fixtures and policy evaluation (#60)
- Redaction-safe evidence references and audit case bundles (#59)
- Approval-request wire contract in `internal/approval` (#58)
- Versioned action-event contract in `internal/model` (#57)
- Update detection via `corekit/updatecheck` (#66)

#### Fixed
- Repair CI workflow permissions and release signing (#68)
- Chain-anchor checkpoint for audit-log truncation detection (#65)
- Use cosign v3 `--bundle` flag for GoReleaser signing (#69)

#### Changed
- Split CLI subcommands into per-command packages (#61)

#### CI & Security
- Emit build-provenance attestation for release artifacts (#56)
- SHA-pin third-party GitHub Actions and add zizmor workflow-security linting (#55)
- Add pinned govulncheck job to CI (#54)
- Add `-shuffle=on` to the test run (#53)

#### Tests
- Add bounded fuzz targets and architecture seam guard (#67)

### [v0.1.0] - 2026-06-26

#### Added
- Go module skeleton and CLI entrypoint (#5)
- MCP config discovery for common AI clients (#6)

#### Docs
- Add community health files: SECURITY, CODEOWNERS, issue templates, badges (#27)
- Add LICENSE, repo topics, and configure squash-only merge (#28)

#### Tests
- Add tests for the CLI entrypoint (#29)
- Add integration tests for OS-backed config and discovery wrappers (#32)

#### CI & Security
- Enable branch protection on main (#30)
- Enable security features and add CodeQL scanning (#31)
- Add GitHub Actions workflow for tests and linting (#33)
