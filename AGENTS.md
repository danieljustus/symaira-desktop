# symaira-desktop — Agent Instructions

## Current product contract

[PB-2026-09-09](docs/product-boundaries.md) keeps Desktop the document/knowledge-work product, usable without Brain. Brain owns optional Browse/Operate and the future credential-management UI; Desktop does not absorb them or become a generic launcher. Preserve direct optional web-worker/credential-service access without requiring Brain memory or a gateway profile. Documents remain authoritative here; only explicit provenance-bearing context is promoted to Brain. Existing runtime contracts remain until verified migrations.

Local-first, self-hostable, agent-native workspace over a single plain-Markdown vault. `symdesk` (Rust core) runs as CLI, stdio MCP server, authenticated self-hosted HTTP document API, or distributed OCR worker. Native SwiftUI apps for macOS (`SymDeskApp`) and iOS (`SymDeskMobile`) open a local/iCloud vault directly or connect to the self-hosted server.

Identity: **Markdown-vault workspace product, and the human shell of the ecosystem.** The separate hub app thesis was abandoned and `symaira-hub` archived on 2026-08-22 (`docs/repo-konsolidierung.md` §7 in the workspace); this is where a person works, while agents talk to the MCP servers directly. A **server-rendered browser UI** (server-side templates + vanilla JS, embedded in the `symdesk` binary) is accepted in principle; see `docs/BROWSER-ACCESS.md`. The HTTP API also serves JSON for native and machine clients.

## Commands

```bash
# Rust core (CLI/MCP/API/worker) — no Go toolchain anywhere (RUST-019)
make build              # → bin/symdesk, bin/symroom -> symdesk (cargo build --release --locked)
make test               # cargo nextest + doc tests for the whole workspace
make lint               # cargo fmt --check, clippy -D warnings, release-signing contract
make rust-gates         # check, lint, test, features, coverage, audit/deny, unsafe inventory, version contract
make port-contract      # Go-free: fixture checksums + frozen replay of every Go-recorded fixture
make port-contract-frozen  # the frozen replay alone, with `go` removed from PATH
make release-contract   # Rust release archive + container smoke contract inputs
make docker-build       # self-host container

# Frozen Go-recorded fixtures: never edit or regenerate by hand (the Go generators are gone).
python3 scripts/rust-port/provenance_check.py [--history]   # --history needs full git history

# Local gate (macOS native / Linux arm64 container)
scripts/rust-port/local-gate.sh macos|linux|all [make-target ...]

# macOS app (XcodeGen required: brew install xcodegen)
xcodegen generate
xcodebuild build -project SymDesk.xcodeproj -scheme SymDesk -destination 'platform=macOS'

# iOS app: open SymDesk.xcodeproj in Xcode, target SymDeskMobile (iOS 18+)

# Release: scripts/release/build.sh → Linux amd64/arm64 (musl) + macOS arm64 archives (symdesk plus a symroom symlink) (.github/workflows/release.yml). Windows and macOS Intel are no longer required (platform scope decision 2026-10-29, #1364).
```

Entry points: `crates/symdesk-cli` (`symdesk`) and `crates/symroom-cli` (the project journal, a library linked into `symdesk` as `symdesk room <args>`; its thin `symroom` binary is a build/test artifact, and a `symroom` name — also via symlink — makes `symdesk` behave like it, dispatched before symdesk's own flag parsing). `symdesk --help` groups the subcommands into Vault, Document, AI, Server and Maintenance families; run it rather than trusting a list here, which drifts with every added command.

**Go history.** The Go implementation (CLI, MCP, API, generators, GoReleaser) was removed in RUST-019. The last commit containing Go is `36aad3d4`, kept on GitHub as branch `oracle-pins/last-go-36aad3d4` (`git show 36aad3d4:cmd/symdesk/main.go`). The last Go release tag is `v0.12.2` (`29520267b84a2293ba20501002cf4deb7f1c93b0`), an ancestor of `36aad3d4`. The committed fixtures under `testdata/port/` and `crates/*/tests/data/` are Go-recorded and byte-frozen; `testdata/port/provenance.json` pins their checksums and the oracle identity.

## Structure

```
crates/                 # Rust workspace (see Cargo.toml)
  symdesk-cli/          #   `symdesk` binary: CLI, stdio MCP server, HTTP API, OCR worker
  symroom-cli/          #   signed project journal: library behind `symdesk room`, plus a thin `symroom` test binary
  symdesk-core/         #   config, paths, shared contracts
  symdesk-vault/        #   vault contract — Markdown files are the SSOT; history, retention, permissions
  symdesk-index/        #   SQLite/FTS5 sidecar + hybrid retrieval (migrations/) — derived, rebuildable
  symdesk-ingest/       #   OCR/ingest pipeline, mail, Paperless/Notion import (migrations/)
  symdesk-render/       #   Markdown → PDF, SymDraw, archive, PDF ops (assets/ fonts, Typst templates)
  symdesk-contacts/     #   contact references (migrations/)
  symdesk-service/ symdesk-protocol/ symdesk-storage/   # service layer, protocol types, self-host storage (incl. PostgreSQL)
  symroom-core/         #   room journal, identity, events
  test-support/         #   shared test helpers
fuzz/                   # cargo-fuzz targets
testdata/port/          # Go-recorded, byte-frozen fixtures (+ provenance.json)
scripts/rust-port/      # frozen-contract runner, provenance check, replay harnesses, local gate
scripts/release/        # Rust release packaging
room/client/            # Swift Project Journal UI module, embedded in the SymDesk app target
meet/                   # nested Swift package (capture, dictation, transcription libraries), embedded in the SymDesk app target
Sources/
  SymDeskCore/   # Swift shared library bridging the core (consumes symaira-corekit, exact-pinned)
  SymDeskApp/    # macOS SwiftUI app
  SymDeskMobile/ # iOS SwiftUI app
Tests/           # 3 Swift test targets (XCTest — needs Xcode toolchain)
docs/            # ARCHITECTURE.md, PLAN.md, SELF_HOSTING.md, rust-port/
```

## Crate Boundaries (replaces the Go facade rules, issue #536)

The absorbed tools (`print`, `seek`, `relate`, `ingest`, `room`) are Rust crates in this workspace and are linked in-process; the former Go facades (`internal/pdf`, `internal/retrieval`, `internal/contacts`, `internal/ingest`) map to `symdesk-render`, `symdesk-index`, `symdesk-contacts`, `symdesk-ingest`.

- Depend on a crate only through its public API; never reach into another crate's private modules or copy its assets. Assets belong to the owning crate (`crates/symdesk-render/assets`, `crates/*/migrations`).
- `symdesk` is the single unified binary and human shell of the ecosystem; the journal is linked in as `symdesk room` (the release archive ships `symroom` only as a symlink to `symdesk`), and the Project Journal surface calls `symdesk room`, falling back to a standalone `symroom` if present (issue #541). `meet/` is a Swift package of capture, dictation and transcription libraries embedded in the SymDesk app target (not linked into the core); the former Meet agent app, the `symmeet` program and `SymMeetMCP` were removed in D4.
- Do not add compile-time dependencies on **separately released** Symaira tools — those are found at runtime with graceful fallback.
- Enforced by the Cargo workspace layout, `cargo clippy -D warnings`, `cargo deny` and the unsafe inventory (`make rust-gates`).

## Conventions (repo-specific)

- **Markdown is the SSOT.** The SQLite sidecar (`crates/symdesk-index`) is a derived FTS5 index — never treat it as authoritative; it must stay rebuildable from the vault.
- **Pure-Rust core** with locked dependencies (`--locked`), static musl Linux release binaries; `deny(unsafe_code)` is the default (inventory in `scripts/rust-port/unsafe-allowlist.json`).
- **Zero stdio pollution** in `symdesk mcp` — stdout carries JSON-RPC frames only; logs to stderr.
- **Swift apps consume `symaira-corekit` exact-pinned**: do not reintroduce app-local Theme/Process-runner code; extend the AppKit modules in `symaira-corekit/swift` (workspace rule, applies here too).
- **GUI work follows the Symaira Interface Guidelines** in `symaira-corekit/swift`: read `swift/GUIDELINES.md`, then `swift/DESIGN.md` and `swift/docs/workspace-foundation.md`. Review `Sources/SymDeskApp`, `Sources/SymDeskMobile` and `room/client/Sources` with `python3 <symaira-corekit>/swift/scripts/gui-review.py <root>` plus the manual checklist in GUIDELINES.md section 13 before a UI change lands.
- **XcodeGen**: `SymDesk.xcodeproj` is generated from `project.yml` — edit `project.yml`, never the `.xcodeproj`.
- **Frozen fixtures:** `testdata/port/**` is Go-recorded and byte-identical; do not normalize, hand-edit or regenerate it. `make port-contract` fails on any drift.
- **CLI commands newer than the Go oracle** (such as `room` in `symdesk --help`) are never added to the recorded help/completion/tree fixtures. Declare them in `crates/symdesk-cli/assets/cli-additions.json` and extend `tests/cli_additions.rs`; the replay tests compare against the recording plus those additions. Rules and how-to: `docs/rust-port/cli-additions.md`.
- **Self-host API is authenticated** — see `docs/SELF_HOSTING.md`; do not add unauthenticated endpoints.
- CI: `.github/workflows/{ci,codeql,container,macos-routing-check,macos-runner,release}.yml` (Rust + Swift only; no `setup-go`).

## Anti-Patterns (this repo)

- Do NOT add a separate SPA / TS / React frontend with its own build toolchain — the decided browser path is server-rendered HTML embedded in the Rust binary (`docs/BROWSER-ACCESS.md`).
- Do NOT rebuild a generic tool launcher here. Being the human shell means owning the vault workspace, not proxying every CLI: a tool that is not part of this product stays bound to the harness by the user.
- Do NOT add compile-time dependencies on **separately released** Symaira tools — those are found at runtime with graceful fallback. The absorbed tools are the opposite case: retrieval, PDF, contacts and ingest are linked directly as the crates `symdesk-index`, `symdesk-render`, `symdesk-contacts` and `symdesk-ingest`, never probed on `PATH`. Do NOT bypass their public APIs.
- Do NOT write vault state only to SQLite — Markdown files first, sidecar follows.
