# Symaira Desktop

> **Accepted product direction — implementation pending:** Desktop remains the independent document and knowledge-work product. Browse/Operate belong to Brain as optional modules, not to Desktop. Direct optional web-worker and credential-service access remains available without a running Brain context/gateway. This accepted target does not change the current CLI or installation instructions below. See [PB-2026-09-09](docs/product-boundaries.md).

[![CI](https://github.com/danieljustus/symaira/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/danieljustus/symaira/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/danieljustus/symaira)](https://github.com/danieljustus/symaira/releases)
[![Rust](https://img.shields.io/badge/rust-1.100-orange.svg)](rust-toolchain.toml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/danieljustus/symaira/badge)](https://scorecard.dev/viewer/?uri=github.com/danieljustus/symaira)
[![Downloads](https://img.shields.io/github/downloads/danieljustus/symaira/total)](https://github.com/danieljustus/symaira/releases)
[![Dependency status](https://deps.rs/repo/github/danieljustus/symaira/status.svg)](https://deps.rs/repo/github/danieljustus/symaira)
[![codecov](https://codecov.io/gh/danieljustus/symaira/graph/badge.svg)](https://codecov.io/gh/danieljustus/symaira)

![Symaira Desktop social preview](docs/assets/social-preview.png)

The local-first Markdown-vault workspace and human-facing shell of the [Symaira](https://github.com/danieljustus?tab=repositories&q=symaira) ecosystem.

A local-first and self-hostable, **agent-native** workspace that unifies documents, notes, knowledge and AI over a single plain-Markdown vault. It is the realization of the "Paperless + Obsidian + Notion AI" dream as *one surface*, deliberately **not** a monolith and without making a proprietary database the source of truth.

**Status:** Working MVP — Rust core (`symdesk`) with CLI, stdio MCP, SQLite/FTS5 sidecar, vault contract v6 ([VAULT.md](VAULT.md)), authenticated HTTP API, durable document queue, Docker deployment, and distributed Tesseract/Ollama OCR workers. The native macOS app provides a live dashboard, editing, sidebar note creation, full-text search, link graph, saved views, document workflow, ingest, companion tools installer, and previews in local and server-connected modes. The iOS companion provides cached on-device search, document filters, Markdown reading, and native Quick Look previews from either Files/iCloud or a connected server. Not yet complete Paperless-ngx parity — the self-hosted path covers central originals, Markdown, index, upload queue, remote OCR, native clients, IMAP mail ingestion, users/groups/document-level permissions, storage-path templating and retention rules, and expiring share links; a browser admin UI remains future work. For recovery guidance, see [BACKUP.md](BACKUP.md).

`symdesk` is a Rust core that can run as a **CLI**, **MCP server**, authenticated **self-hosted document server**, or distributed **OCR worker**. Native SwiftUI apps for macOS and iPhone/iPad can either open a local/iCloud vault directly or connect to the self-hosted server as frontends.

- **Owns:** the Markdown-as-SSOT vault contract, one SQLite sidecar index, the native app, and the runtime composition layer
- **Memory (RAG/graph) is built in:** `symdesk` links the memory library of [Symaira Brain](https://github.com/danieljustus/symaira-brain) and uses Brain's memory database in-process whenever it already exists; without Brain, the memory features are off and everything else works (`symdesk memory status` shows which backend is in use and why). The retired standalone `symmemory` program is only a fallback while it is still on `PATH`.
- **Composes at runtime today:** [`symbrowse`](https://github.com/danieljustus/symaira-brain) (web clipping — a module of Symaira Brain) and [`symvault`](https://github.com/danieljustus/symaira-vault) (secrets resolution), detected dynamically via `PATH` probe (the core never depends on their presence and degrades gracefully).
- **Ships in-repo:** the tools absorbed by the repo consolidation live here as [`meet/`](meet/) (meeting capture, transcription and dictation libraries embedded in the macOS app) and as Rust crates under [`crates/`](crates/): `symdesk-render` (Markdown → PDF, SymDraw, archive; former `symaira-print`), `symdesk-contacts` (contact references, former `symaira-relate`), `symdesk-index` (sidecar and hybrid search, former `symaira-seek`), `symdesk-ingest` (OCR/ingest, former `symaira-ingest`), and `symroom-core`/`symroom-cli` (signed project journal, former `symaira-room`). PDF rendering, contact references, hybrid search, ingest, and the room logic are linked into `symdesk` in-process, so there is no separate `symprint`, `symrelate`, `symseek`, `symingest` or `symroom` product binary (the journal is `symdesk room ...`, and its `room_*` MCP tools are served by `symdesk mcp` too, so agents register one server; a `symroom` name is only a symlink to `symdesk`) to install any more. Meet is hosted by the app: recording, its consent step and the menu bar controls run inside the Symaira Desktop process (permissions are requested only when you start a recording, and nothing outside the app's own consent button can start one); the former separate SymMeet menu-bar agent, the `symmeet` program and its MCP server are retired (removed in D4; migration notes in [`meet/README.md`](meet/README.md): quit and remove the old app, grant the permissions to Symaira Desktop again, dictation settings are copied once, recordings in `~/.local/share/symmeet` are used as they are). Room is not a second exception any more: the journal is linked into `symdesk` and reachable as `symdesk room ...`, and its SwiftUI module in [`room/client/`](room/client/) is embedded in the app as the Project Journal surface, which calls `symdesk room` (falling back to a standalone `symroom` binary if one is installed). See `docs/repo-konsolidierung.md` §10 in the workspace.
- **Runs on:** macOS Apple Silicon, Linux amd64/arm64, Docker/Compose, Raspberry Pi, Mac mini, NAS-class hosts, and Home Assistant OS as an app/add-on
- **Delegates (does not rebuild):** spreadsheets → LibreOffice; code editing → editor plugins + agent orchestration; Obsidian Canvas/whiteboards → Obsidian; iCloud sync → the OS
- **Language:** Rust (core) + Swift/SwiftUI (app). **License:** Apache-2.0

[![SymDesk architecture](assets/symdesk-architecture.png)](assets/symdesk-architecture.svg)

## Status and stability

Symaira Desktop is in **active development and pre-1.0**: the `symdesk` CLI,
MCP tools, vault contract and `/api/v1` server contract are stabilizing but
may still change between releases. The current release is a working MVP — see
the status summary above for what works today. Per-release notes are in
[release-notes.md](release-notes.md) and on the
[GitHub Releases](https://github.com/danieljustus/symaira/releases)
page; the near-term roadmap is in [docs/PLAN.md](docs/PLAN.md).

## Why Symaira Desktop

- One plain-Markdown vault remains the source of truth instead of locking data into a proprietary database.
- The CLI, MCP server, and native macOS app share the same service layer and contracts.
- Symaira tools are composed at runtime, so optional capabilities degrade gracefully when a companion tool is unavailable.
- Local-first and self-hosted modes both keep documents, indexes, and configuration under the user’s control.
- OCR jobs can run beside the server or be leased to a stronger Mac/Linux worker, including a MacBook using a local Ollama vision model.

## Supported platforms

| Surface | Supported targets |
| --- | --- |
| Native macOS app and CLI | Apple Silicon (arm64) |
| Native mobile app | iOS / iPadOS |
| CLI, self-hosted server and CI | Linux amd64 / arm64 |
| Browser access | Web, within the documented implementation status above |

Windows and Intel macOS are unsupported and receive no CI or release artifacts
(see [#1364](https://github.com/danieljustus/symaira/issues/1364)).
Windows-only source was removed in [#1366](https://github.com/danieljustus/symaira/issues/1366);
Go-recorded fixtures with Windows observations remain frozen as historical contract evidence.

## Installation

### CLI from GitHub Releases

Download the archive for your platform from the [latest GitHub Release](https://github.com/danieljustus/symaira/releases/latest), extract it, and place `symdesk` on your `PATH`.

### Verify a GitHub Release

Release archives and `checksums.txt` are signed with keyless Cosign using the
GitHub Actions OIDC identity. Download the matching `.sig` and `.pem` files
alongside the archive and checksum manifest, then verify them without a
long-lived signing key:

```sh
VERSION=0.17.0
ARCHIVE="symaira-desktop_${VERSION}_darwin_arm64.tar.gz"
IDENTITY='https://github.com/danieljustus/(symaira|symaira-desktop)/.github/workflows/release.yml@refs/tags/v.*'
ISSUER=https://token.actions.githubusercontent.com

cosign verify-blob "$ARCHIVE" \
  --signature "$ARCHIVE.sig" \
  --certificate "$ARCHIVE.pem" \
  --certificate-identity-regexp "$IDENTITY" \
  --certificate-oidc-issuer "$ISSUER"
cosign verify-blob checksums.txt \
  --signature checksums.txt.sig \
  --certificate checksums.txt.pem \
  --certificate-identity-regexp "$IDENTITY" \
  --certificate-oidc-issuer "$ISSUER"
shasum -a 256 -c checksums.txt
```

The identity expression deliberately accepts both `danieljustus/symaira`
(artifacts signed after the repository rename) and
`danieljustus/symaira-desktop` (artifacts signed before it). GitHub
redirects old repository URLs, so previously published links keep
working; the old identity stays only for verifying those older
artifacts, not for a new signing identity.

Repeat the archive verification command for the `.tar.gz` or `.zip` selected
for your platform. The signature and certificate files are release assets;
they are not included inside the archive.

### CLI from source

```sh
cargo install --locked --git https://github.com/danieljustus/symaira symdesk-cli --bin symdesk
```

### Native macOS app from source

The SwiftUI app currently builds from source on Apple Silicon with macOS 15 or newer:

```sh
brew install xcodegen
xcodegen generate
xcodebuild build -project SymDesk.xcodeproj -scheme SymDesk -destination 'platform=macOS'
```

### Native iPhone/iPad app from source

The mobile companion supports iOS 18 or newer. Generate the project, open it in
Xcode, choose your development team for the `SymDeskMobile` target, and run it
on an iPhone or iPad:

```sh
xcodegen generate
open SymDesk.xcodeproj
```

On first launch, choose a vault in Files/iCloud or enter a SymDesk Server URL
and token. Server snapshots are searched on-device and originals are downloaded
only when a preview is opened.

To create and validate a signed App Store Connect archive locally, use the
repository script on a Mac with Xcode 26.x and the required Apple signing
profiles installed:

```sh
IOS_VERSION=0.17.0 \
IOS_BUILD_NUMBER=1 \
DEVELOPMENT_TEAM=M4744F3TAA \
bash scripts/release-ios.sh
```

The script validates the main app, Share Extension, Widget, bundle identifiers,
versions, build number, and privacy manifests. Add `--upload` only when
`APP_STORE_CONNECT_API_KEY_ID`, `APP_STORE_CONNECT_API_ISSUER_ID`, and
`APP_STORE_CONNECT_API_PRIVATE_KEY_PATH` point to credentials managed outside
the repository. Use `bash scripts/release-ios.sh --dry-run` to validate the
source configuration without signing credentials or Xcode.

## Usage

```sh
export SYMDESK_VAULT=~/Vault   # or configure via config file / --vault

symdesk index                  # index the vault into the sidecar
symdesk ls                     # list notes
symdesk search "invoice 2026"  # FTS5 full-text search
symdesk note new "My Note"     # create a note (frontmatter per vault contract)
symdesk props <file>           # frontmatter properties
symdesk backlinks <file>       # incoming wikilinks
symdesk graph                  # nodes + edges for the link graph
symdesk relations inverse <file>  # notes that reference a file via properties/wikilinks
symdesk relations related <file>  # related entities and notes for a file (alias: `related <file>`)
symdesk views ...              # saved database views
symdesk ingest <file>          # copy a document into inbox/ + create a stub note
symdesk ingest reocr <archive-path>  # re-run OCR/extraction for an already-ingested document (or --document-id)
symdesk rules list|add|update|delete|test|dry-run  # manage document classification rules
symdesk mail rules list|create|update|delete       # manage configured IMAP mail accounts (create/update read JSON from stdin)
symdesk ask "question?"        # AI answer grounded in vault search results
symdesk meeting available      # list Meet recordings ($XDG_DATA_HOME/symmeet) not yet imported into the vault
symdesk meeting import <id>    # import one Meet recording as a vault meeting note (importing again is a no-op)
symdesk meeting list           # list imported meeting notes
symdesk meeting show <file>    # show one imported meeting note
symdesk meeting refresh <file> [--apply]  # preview (or apply) a transcript re-export from the recording
symdesk meeting segments <file>  # time-coded transcript segments of the note's recording
symdesk meeting speakers <file>  # speakers of the note's recording with their labels
symdesk meeting speaker label <file> <speaker-id> <label>      # name a speaker (1-128 characters, not blank, no control characters; never changes transcript text; then `meeting refresh <file> --apply`)
symdesk meeting speaker merge <file> <from-speaker-id> <to-speaker-id>  # merge one speaker into another (applied to the note transcript, unlike `symmeet export`)
symdesk meeting speaker split <file> <speaker-id> --segment <segment-id>  # give one segment a new speaker (applied to the note transcript; the new `speaker_split_*` speaker is listed but cannot be labeled or merged)
symdesk meeting speaker reset <file>  # discard all speaker edits of the recording
symdesk events --json          # NDJSON change stream (used by the app)
symdesk recipe validate .symdesk/recipes/daily.yml  # validate automation without running it
symdesk recipe run .symdesk/recipes/daily.yml       # stage runner proposals for review
symdesk recipe diff <run-id>                         # inspect proposed files
symdesk recipe accept <run-id>                       # apply an approved proposal
symdesk mcp                    # stdio MCP server for agents: vault tools plus the project-journal `room_*` tools (one registration; `--allow-write` enables the mutating ones, incl. the former `symingest` write tools; mapping and omissions: docs/mcp-ingest-migration.md)
symdesk serve                  # authenticated self-hosted API + durable queue
symdesk worker --server ...    # remote Tesseract/Ollama OCR worker
symdesk doctor                 # health check
symdesk room ...                # project journal (signed rooms, notes, decisions, runs); see `symdesk room --help`; `symdesk room mcp` serves the journal tools alone
symdesk config path            # resolved config file path
symdesk config get [key]       # print resolved configuration (all keys or one)
symdesk config set <key> <value>  # update a config value
symdesk config init            # create the default config file
symdesk version --json         # {"tool":"symdesk","version":...,"schema_version":1}
```

## MCP: the former `symingest` tools

`symdesk mcp` is read-only by default: it lists `list_jobs` and `list_rules` (plus the
read tools). Register `symdesk mcp --allow-write` to get the write tools of the retired
`symingest mcp`: `ingest_file`, `retry_job`, `reocr`, `add_rule`, `delete_rule`,
`split_pdf`, `merge_pdf`, `rotate_pdf` and `import_paperless` (the Paperless-ngx API
import; the instance URL and the token reference come from the server environment, not
from the tool call). `start_watch` and `stop_watch` are **not** offered: the Rust port has
no ingest worker to delegate to, and a watch tied to one MCP session is the wrong
contract. Name mapping, argument differences and the reasoning:
[docs/mcp-ingest-migration.md](docs/mcp-ingest-migration.md).

## CLI sample

```text
$ symdesk version --json
{"tool":"symdesk","version":"0.17.0","schema_version":1}
```

## Development

The core is a Rust workspace pinned by `rust-toolchain.toml`. The Go implementation was retired in RUST-019: its last commit is `36aad3d4`, kept on GitHub as branch `oracle-pins/last-go-36aad3d4`, where the Go sources stay readable. The last Go release tag is `v0.12.2` (`29520267`), an ancestor of `36aad3d4`.

```sh
make build          # → bin/symdesk, bin/symroom -> symdesk (release, stamped with VERSION)
make test           # cargo nextest + doc tests for the whole workspace
make lint           # cargo fmt --check, clippy -D warnings, release-signing contract
make rust-gates     # check, lint, test, features, coverage, audit/deny, unsafe inventory, version contract
make port-contract  # Go-free: fixture checksums + frozen replay of every Go-recorded fixture
docker compose build # multi-architecture-compatible Linux server/worker image
```

Embedded memory is on by default: the `embedded-memory` cargo feature of `symdesk-cli` is a default feature, so
release builds carry it. `SYMDESK_MEMORY` selects the backend: `auto` (default: the Brain memory database when it
already exists, else the `symmemory` program when installed, else "memory unavailable" — never an error and never
creates a database), `embedded` or `process`. `symdesk memory status [--json]` predicts the selection the next memory command
will make, performing no write and never opening your database with SQLite (it migrates nothing, changes no file mode and creates,
removes, locks or changes no database, `-wal`, `-shm` or folder entry: it copies the database and its `-wal` with plain reads into
a private `0700` directory under `TMPDIR`, as much temporary space as the files take and at most 512 MiB, reads the schema from that
copy and removes it again; where no copy can be had, because the files are too large or keep changing or the temp directory is
unusable, it reports `unchecked` with a `schema_check` reason, conservatively). It shares the existence check, Brain's own folder rule (a symlinked folder is refused) and the schema
refusals with the real selection and predicts, from permissions, the write access Brain's open needs (a read-only folder without
existing `-wal`/`-shm` files, a read-only file that needs a migration); `schema_action` says when the first command will update an
older database. It reports the resolved database path and its schema state. Build the process-only configuration with
`cargo build -p symdesk-cli --no-default-features`. See `docs/one-core/k1-memory.md` §11 for selection, the database
location and the known limits.

The committed Go-recorded fixtures under `testdata/port/` are replayed by the Rust tests without Go;
`python3 scripts/rust-port/provenance_check.py [--history]` verifies their checksums and, with the
full git history, their recorded Go source hashes.

### macOS app (requires xcodegen)

```sh
xcodegen generate
xcodebuild build -project SymDesk.xcodeproj -scheme SymDesk -destination 'platform=macOS'
```

## Document workflow (vault contract v6)

```sh
symdesk docs list --type invoice          # list indexed documents, with filters
symdesk docs review                       # list documents needing review (low-confidence / missing metadata)
symdesk docs status <file> paid           # set document status (open|paid|submitted|done|...) (alias: `doc status`)
symdesk docs due <file> 2026-12-31        # set document due date (ISO-8601) (alias: `doc due`)
symdesk duplicates                        # list groups of possible duplicate documents (SimHash)
symdesk duplicates similar <file>         # find near-duplicates of one file (alias: `similar <file>`)
symdesk demo init [dir]                   # materialise the built-in demo vault
symdesk demo init --size large [dir]      # materialise a deterministic 10k-document benchmark vault
```

All commands support `--json` for machine-readable output.

### Command groups and retired aliases

`symdesk --help` groups every command under **Vault**, **Document**, **AI**,
**Server**, and **Maintenance** headings instead of one flat alphabetical
list. Four pairs of near-synonym commands were collapsed into one command
each with subcommands; the old names still work exactly as before (same
flags, same `--json` output) but no longer appear in `--help`:

| Current command | Retired hidden alias |
| --- | --- |
| `docs status` / `docs due` / `docs type` / `docs correspondent` / `docs tag` / `docs asn` | `doc status` / `doc due` / `doc type` / `doc correspondent` / `doc tag` / `doc asn` |
| `duplicates similar <file>` | `similar <file>` |
| `relations related <file>` | `related <file>` |

`note` and `notebook` remain separate commands (different concepts), just
grouped together under **Vault**.

### Large-vault performance baseline

The Go benchmark harness (`make benchmark-large`) was retired with the Go tree. The historical Go baselines (2026-07-11, Apple M4 Pro: 3.44 s for one index-and-search pass over the deterministic 10,000-document fixture; 2026-07-19: 488 ms for one `symdesk graph` pass with Memory entities present) and the Go/Rust paired benchmark results are retained under `docs/rust-port/results/`. The core budget remains a typical search below 100 ms after indexing. App measurements (grid scrolling, graph render, viewer-open time) stay manual.

### Reviewed recipes (optional)

Recipes live in `.symdesk/recipes/*.yml`. They declare an allowed trigger, an
explicit tool allow-list, and a hard `write_cap`. `symdesk` delegates execution
to the runner named by `recipe_runner` (config or `SYMDESK_RECIPE_RUNNER`)
through a versioned JSON request/response contract; the runner can only
propose file contents. No runner ships by default — without `recipe_runner`,
`validate` and `accept` still work and `run` reports that none is configured. Each run is retained in
`.symdesk/runs/<id>/` as JSON plus a readable Markdown trace. No proposal
changes the vault until `symdesk recipe accept <id>` is invoked; rejected runs
remain available for inspection.

### AI (optional, local-first or cloud)

`symdesk ask` and `symdesk transform` support both local models via Ollama and cloud providers (Anthropic Claude). If no provider is configured, the system degrades honestly by explaining the missing configuration and returning search results.

#### Local AI (Ollama)

To use a local model, configure the Ollama endpoint and model name:

```sh
export SYMDESK_LLM_PROVIDER=ollama      # default
export SYMDESK_OLLAMA_URL=http://localhost:11434
export SYMDESK_OLLAMA_MODEL=llama3.2     # optional, default llama3.2
```

The answer language is selected from the query by default. Set `language` in
the config file or use `SYMDESK_LANG` to force a language for both `ask` and
`transform`:

```sh
export SYMDESK_LANG=English
```

#### Cloud AI (Anthropic Claude)

To use Anthropic's Claude models, set the provider, model, and API key:

```sh
export SYMDESK_LLM_PROVIDER=anthropic
export SYMDESK_LLM_MODEL=claude-sonnet-5  # optional, default claude-sonnet-5
```

Anthropic output is limited to `max_tokens = 8192` by default. Override it in
the config file or with `SYMDESK_MAX_TOKENS`. If Anthropic stops at that limit,
the stream ends with an explicit output-truncated notice instead of silently
cutting off.

The API key (`SYMDESK_LLM_API_KEY`) is resolved dynamically in priority order:

1. **Environment Variable**: Directly set `SYMDESK_LLM_API_KEY`.
2. **Symvault (1Password)**: If `symvault` is installed on your `PATH`, you can set the key to a `symvault` secret reference:
   ```sh
   export SYMDESK_LLM_API_KEY="op://vault/item/llm-api-key"
   ```
3. **macOS Keychain Fallback**: If no key is set in the environment, `symdesk` checks the macOS Keychain for a password under service `symaira-desktop` and account `llm-api-key`. You can store it using:
   ```sh
   security add-generic-password -s symaira-desktop -a llm-api-key -w "your-api-key-here"
   ```

## What can be built and connected?

| Artifact | Build/run target | Storage and processing | Connects to |
| --- | --- | --- | --- |
| `symdesk` CLI/MCP | macOS Apple Silicon; Linux amd64/arm64 | Local vault and optional Symaira tools | Shell, agents, native Mac app |
| SymDesk Server container | Docker/Compose on Mac mini, Raspberry Pi 4/5 (64-bit), Linux server or NAS | Owns vault, originals, FTS index and durable OCR queue | Mac app, iOS app, workers |
| Home Assistant app/add-on | Home Assistant OS on aarch64/amd64 | Persistent `/data/vault`; optional in-container Tesseract | Mac app, iOS app, remote workers |
| Remote OCR worker | macOS or Linux | Downloads one leased original, runs Tesseract or local Ollama, returns text | One SymDesk Server |
| `SymDesk.app` | macOS 15+ | Direct local vault **or** native server frontend; edits and uploads | Local CLI or SymDesk Server |
| SymDesk for iPhone/iPad | iOS/iPadOS 18+ | Direct Files/iCloud reader **or** cached server frontend | Files provider or SymDesk Server |

The server and clients use the same versioned `/api/v1` contract. Access tokens
are stored in Apple Keychain. A plain HTTP server should only be used on a
trusted LAN; use HTTPS or a VPN for access outside it.

## Self-hosting quick start

Create a random token and start the server:

```sh
export SYMDESK_SERVER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d symdesk-server
```

The persistent vault and server state are stored in `./data`. Connect the Mac
or iOS app to `http://SERVER-IP:8787` with the same token. Do not forward that
plain HTTP port directly to the internet.

To process OCR on the server with Tesseract:

```sh
docker compose --profile local-processing up -d
```

To keep a Raspberry Pi or Mac mini focused on storage and run OCR through
Ollama on a MacBook instead, give the worker its own credential instead of
reusing the client/admin token — a worker token can only lease, download and
complete OCR jobs, not read or write arbitrary vault files:

```sh
export SYMDESK_WORKER_TOKEN="$(openssl rand -hex 32)"
docker compose up -d symdesk-server  # picks up SYMDESK_WORKER_TOKEN automatically

ollama pull gemma3
symdesk worker \
  --server http://SERVER-IP:8787 \
  --token "$SYMDESK_WORKER_TOKEN" \
  --engine ollama \
  --ollama-model gemma3
```

Existing single-token deployments keep working unchanged: leave
`SYMDESK_WORKER_TOKEN` unset and workers can keep authenticating with
`SYMDESK_SERVER_TOKEN` during the migration. See
[Self-hosting SymDesk](docs/SELF_HOSTING.md) for the full migration path.

The worker may come and go. Pending jobs remain on the server, expired leases
are recovered, and no network share needs to be mounted on the MacBook. For a
full Docker command, Home Assistant installation, storage layout, HTTPS advice,
backup notes and worker options, see [Self-hosting SymDesk](docs/SELF_HOSTING.md).

