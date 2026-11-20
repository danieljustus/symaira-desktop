# MCP Migration Matrix — SymIngest & SymSeek → symdesk

> Last updated: 2026-11-19 (desktop#1400) · Covers the absorbed SymIngest (13 tools) and
> SymSeek (12 tools) MCP contracts against the unified `symdesk mcp`
> surface. This file is the checked-in source of truth for the migration
> path (issue #598).

## How to read this matrix

- **Alias** — `symdesk mcp` serves the legacy tool name with a compatible
  request/response schema, delegating to the exact same handler as the
  canonical tool. No client change needed beyond pointing at `symdesk mcp`.
- **Added** — a tool the Go recordings never had, declared in
  `tools-additions.json` and served by `symdesk mcp --allow-write`
  ([rust-port/mcp-additions.md](rust-port/mcp-additions.md)).
- **Sidecar (CLI)** — the capability exists in `symdesk`, but only as a
  CLI command, not as an MCP tool. Migrate the workflow to the listed
  command; an MCP tool is intentionally not exposed.
- **Successor** — no 1:1 contract, but a semantic successor exists. The
  workflow migrates to the successor; schemas differ.
- **None** — `symdesk` does not provide this capability. Use the listed
  workflow instead; do not expect the old tool to be served.

## symingest (13 tools)

Detail per tool, argument differences and the tests: [mcp-ingest-migration.md](mcp-ingest-migration.md).
All write tools below are listed and callable only with `--allow-write`
(`symdesk mcp` without it lists `list_jobs` and `list_rules` only).
The alias rows share the name of the legacy tool, but not always its argument
names (`ingest_file.path` → `source_path`, `retry_job.job_id` → `id`,
`delete_rule.rule_id` → `id`): see the detail note.

| Legacy tool        | Status        | symdesk equivalent                       | Notes |
|--------------------|---------------|------------------------------------------|-------|
| `ingest_file`      | **Alias**     | `desk_ingest`                            | Ingests a file into the vault (a note plus the archived original). Legacy `path` is accepted; the answer is symdesk's `{"path": …}`, not symingest's envelope (field table in [mcp-ingest-migration.md](mcp-ingest-migration.md)). |
| `list_jobs`        | **Alias**     | `desk_ingest_jobs`                       | Lists the ingestion job queue. |
| `retry_job`        | **Alias**     | `desk_ingest_retry`                      | Retries a failed job by ID. |
| `import_paperless` | **Added**     | `import_paperless`                       | Paperless-ngx API import (the importer of `symdesk paperless migrate`). URL and token come from the server configuration (`PAPERLESS_URL`, `SYMDESK_PAPERLESS_TOKEN_REF`), not from the call. The filesystem-export import stays `symdesk paperless import <export-dir>` (CLI only). |
| `add_rule`         | **Alias**     | `desk_rules_add`                         | Adds a classification rule (pattern/kind/value); gated behind the mutation gate like the other write tools. |
| `delete_rule`      | **Alias**     | `desk_rules_delete`                      | Deletes a classification rule by ID. |
| `list_rules`       | **Alias**     | `desk_rules_list`                        | Lists the configured classification rules. |
| `merge_pdf`        | **Alias**     | `desk_merge_pdf`                         | Merges two or more PDFs via `qpdf` (also `symdesk ingest merge`). Requires qpdf on PATH. The answer is symdesk's `{"output": …}`, not Go's `{status, output_paths, ingested_paths}`. A call by this name keeps its paths in the vault (Go accepted any path), whatever argument names it uses. |
| `reocr`            | **Alias**     | `desk_ingest_reocr`                      | Re-runs OCR/extraction for an already-ingested document by ID or archived path (also `symdesk ingest reocr`). |
| `rotate_pdf`       | **Alias**     | `desk_rotate_pdf`                        | Rotates pages by 90° multiples via `qpdf` (also `symdesk ingest rotate`). Requires qpdf on PATH. The answer is symdesk's `{"output": …}`, not Go's `{status, output_paths, ingested_paths}`. A call by this name keeps its paths in the vault (Go accepted any path), whatever argument names it uses. |
| `split_pdf`        | **Alias**     | `desk_split_pdf`                         | Splits a PDF after given pages via `qpdf` (also `symdesk ingest split`). Requires qpdf on PATH. The answer is symdesk's `{"parts": […]}`, not Go's `{status, output_paths, ingested_paths}`. A call by this name keeps its paths in the vault (Go accepted any path), whatever argument names it uses; without `output_dir` the parts go to `<input>.parts`, as in Go. |
| `start_watch`      | None          | — (no MCP tool, no CLI equivalent yet)   | Deliberate omission (#1400, supersedes the #637 note). The Rust port has no ingest worker: `symdesk events` does **not** start the inbox watcher (see its source header), so the earlier pointer to `symdesk events` / `symdesk consume set-path` was wrong. A session-scoped MCP watcher would be new product logic with the wrong lifetime. Use `ingest_file` per file, or `symdesk ingest <file>` from a script. Reasoning: [mcp-ingest-migration.md](mcp-ingest-migration.md). |
| `stop_watch`       | None          | —                                        | ditto — nothing to stop. |

## symseek (12 tools)

| Legacy tool                  | Status        | symdesk equivalent            | Notes |
|------------------------------|---------------|-------------------------------|-------|
| `search_documents`           | **Alias**     | `desk_search`                 | Full-text search over vault content with the same `query` argument. |
| `list_documents`             | **Alias**     | `desk_docs`                   | Lists indexed documents (adds filters; superset of the legacy list). |
| `index_document`             | Sidecar (CLI) | `symdesk index [path]`        | Index a single document into the sidecar. |
| `read_document`              | Sidecar (CLI) | `symdesk get [file]`          | `get` returns document properties; read the note body via the vault file itself or `desk_search`. |
| `get_context`                | Successor     | `notebook_get` / `notebook_ask` | Legacy folder-context → notebook (named bounded source set). Schemas differ. |
| `get_contexts`               | Successor     | `notebook_list`               | List contexts → list notebooks. |
| `set_context`                | Successor     | `notebook_create` + `notebook_add_source` | Create a bounded context for scoped AI grounding. |
| `index_url`                  | Successor     | `desk_clip`                   | URL → vault note (clip saves a note; it does not index into the sidecar). |
| `get_document_extractions`   | None          | —                             | Structured field extractions are not a separate retrievable store; use `desk_docs` (metadata) + `desk_props` (frontmatter). |
| `list_extractions`           | None          | —                             | ditto |
| `search_extractions`         | None          | —                             | ditto |
| `multi_get`                  | None          | —                             | No multi-document read tool. Loop `desk_docs`/`desk_search` per document. |

## symroom (8 tools): one server

The project journal (formerly the separate tool `symroom`, now linked into
`symdesk`) has its own MCP server, `symdesk room mcp` (`symroom mcp` through the
`symroom` symlink). Its eight tools are **also served by `symdesk mcp`**, appended
after the recorded catalog (see [rust-port/mcp-additions.md](rust-port/mcp-additions.md)).
Register only `symdesk mcp`; an existing `symdesk room mcp` registration keeps
working unchanged and returns the same result bytes.

| Tool | Mode in `symdesk mcp` | Effect |
|------|-----------------------|--------|
| `room_status`, `room_journal_tail`, `room_artifact_list`, `room_run_wait` | listed in read-only and read-write mode | read the journal; none writes |
| `room_note_post`, `room_artifact_link`, `room_run_request`, `room_checkpoint_request` | only with `--allow-write` | append a signed event |

`symdesk mcp` has no `-room` / `-identity` flags: the room is `$SYMROOM_ROOM_DIR`
(default: the server's working directory) and the signing identity comes from the
journal's usual chain (`SYMROOM_DEFAULT_IDENTITY`, `.symroom.toml`, global
config). A missing identity fails the write call, not the server. No tool grants
an approval: `room_run_request` requests, `room_run_wait` only waits.

The working directory is a risky default. When it is not an initialized room (no
`room.toml`), every write tool fails with `not a room` and writes nothing, so a server
started in `$HOME` or a vault never creates a `journal/` there. Set `SYMROOM_ROOM_DIR`
in the MCP registration to use the journal tools. (`symdesk room mcp` keeps the
recorded behaviour: its room is the explicit `--room` flag.)

## Summary

25 legacy tools → **12 aliases**, **1 added** (`import_paperless`), **2 sidecar
(CLI)**, **4 successors**, **6 none**.

## Migrating the Hermes configuration

Hermes currently registers the legacy binaries:

```bash
hermes mcp list            # shows symingest + symseek entries
```

### Switch

1. Install/update `symdesk` (Homebrew: `brew install danieljustus/tap/symdesk`).
2. Remove the legacy servers:
   ```bash
   hermes mcp remove symingest
   hermes mcp remove symseek
   ```
3. Add the unified server (once). `--allow-write` is what lists the write tools
   (`ingest_file`, `add_rule`, `import_paperless`, …); without it the server is
   read-only and lists `list_jobs` / `list_rules` only:
   ```bash
   hermes mcp add symdesk --command "symdesk mcp --allow-write"
   ```
   If you also registered the project journal (`symdesk room mcp` or `symroom mcp`),
   remove that entry: `symdesk mcp` serves the same `room_*` tools.
4. In the Hermes profile config, replace any tool references that used the
   legacy names (`ingest_file`, `search_documents`, …) with the alias names
   — the aliases are served by `symdesk mcp` with compatible schemas, so
   only the server URL/command changes.

### Removing the disabled `symingest` sidecar (issue #637)

The `symingest` Homebrew formula has been `disable!`d since 2026-08-24. Once
the matrix above is verified, uninstall the binary:

```bash
brew uninstall danieljustus/tap/symingest
hermes mcp remove symingest   # if still registered
```

Nothing in the matrix depends on it any more: every tool it served is either
served by `symdesk mcp` directly (aliases, `import_paperless`), available as a
`symdesk` CLI command (sidecar), replaced by a successor, or deliberately dropped
(`start_watch`/`stop_watch`: no replacement service exists yet; see
[mcp-ingest-migration.md](mcp-ingest-migration.md)).

### Verification

```bash
# The legacy names must appear in tools/list (write tools need --allow-write):
echo '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' | symdesk mcp --allow-write | grep -E 'ingest_file|import_paperless|search_documents|list_jobs|retry_job|list_documents'
# Spot-check one legacy call:
echo '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_jobs","arguments":{}}}' | symdesk mcp
```

### Rollback

Re-install the archived formulas only if you still have a working bottle:

```bash
brew install symingest symseek
hermes mcp remove symdesk
hermes mcp add symingest --command "symingest mcp"
hermes mcp add symseek --command "symseek serve"
```

> The archived formulas are **disabled**, not deleted — reinstall works from
> a local bottle or by building from the archived source. After the migration
> is verified, uninstall them to remove the operational dependency.

### Out of scope

- Reintroducing separate `symingest` / `symseek` product repos or binaries.
- Renaming canonical `desk_*` tools for cosmetic parity.
- Faking any of the "none" capabilities (6 tools) with schema-incompatible adapters.
