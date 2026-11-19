# `symingest mcp` → `symdesk mcp`

Issue [desktop#1400](https://github.com/danieljustus/symaira-desktop/issues/1400):
`symingest mcp` (retired, 13 tools) against `symdesk mcp`. The general matrix for
SymIngest and SymSeek is [MCP-MIGRATION.md](MCP-MIGRATION.md); this note is the
exact answer for the 13 ingest tools, the decisions behind it and the tests that
pin it.

## Read this first: the measurement in #1400 was read-only

`symdesk mcp` is read-only unless started with `--allow-write`. Without it,
`tools/list` shows exactly four ingest tools (`desk_ingest_jobs`, `desk_rules_list`
and their legacy names `list_jobs`, `list_rules`); that is the list reported in the
issue. With `--allow-write`, ten of the thirteen legacy names are listed (as legacy
alias and as `desk_*` tool). Register the server as `symdesk mcp --allow-write` to
get the write tools; the read-only default is deliberate and unchanged.

Of the three names that were genuinely missing, one is added (`import_paperless`)
and two are a documented omission (`start_watch`, `stop_watch`).

## Mapping

Name compatibility is complete for the served tools. **Argument names are not
always the legacy ones**: the legacy aliases (`ingest_file`, `retry_job`, …) are
served by the recorded `desk_*` handlers and advertise their schemas, which are
frozen (`testdata/port/mcp/`). Clients that registered `symingest` must adapt the
arguments listed in the last column; the tool names need no change.

| `symingest` tool | `symdesk mcp` | `tools/list` | Status | Argument differences to the legacy schema |
|---|---|---|---|---|
| `add_rule` | `add_rule` = `desk_rules_add` | `--allow-write` | present (alias) | none (`pattern`, `kind`, `value`) |
| `delete_rule` | `delete_rule` = `desk_rules_delete` | `--allow-write` | present (alias) | `rule_id` → `id` |
| `import_paperless` | `import_paperless` | `--allow-write` | **added** (declared addition) | `base_url`, `token`, `vault_path`, `archive_path`, `db_path`, `report_path` are not arguments (see below); `since`, `limit`, `ids`, `preserve_storage_paths`, `dry_run` unchanged |
| `ingest_file` | `ingest_file` = `desk_ingest` | `--allow-write` | present (alias) | `path` → `source_path`; no `vault_path`, `archive_path`, `category`, `tags`, `correspondent`, `document_type` |
| `list_jobs` | `list_jobs` = `desk_ingest_jobs` | both modes | present (alias) | no `limit` argument (first page of 100) |
| `list_rules` | `list_rules` = `desk_rules_list` | both modes | present (alias) | none |
| `merge_pdf` | `merge_pdf` = `desk_merge_pdf` | `--allow-write` | present (alias) | `inputs`, `output` (needs `qpdf` on `PATH`) |
| `reocr` | `reocr` = `desk_ingest_reocr` | `--allow-write` | present (alias) | `document_id`, `source` kept; `archive_path` added; no `vault_path`, `lang` |
| `retry_job` | `retry_job` = `desk_ingest_retry` | `--allow-write` | present (alias) | `job_id` (integer) → `id` (string) |
| `rotate_pdf` | `rotate_pdf` = `desk_rotate_pdf` | `--allow-write` | present (alias) | `input`, `output`, `degrees`, `pages` (needs `qpdf`) |
| `split_pdf` | `split_pdf` = `desk_split_pdf` | `--allow-write` | present (alias) | `input`, `at`, `output_dir` (needs `qpdf` on `PATH`) |
| `start_watch` | — | never | **omitted on purpose** | see below |
| `stop_watch` | — | never | **omitted on purpose** | see below |

The legacy argument lists come from the `symingest` MCP source recovered from git
history (`c4ca325a3:ingest/internal/mcp/mcp.go`, ten tools; the three PDF tools
were registered from a file that is not in that snapshot, so their legacy
arguments are not compared here). In read-only mode every write tool is absent
from `tools/list` and `tools/call` answers `-32601 Unknown tool: <name>`.

## `import_paperless` (added)

Defined in `crates/symdesk-cli/src/mcp/assets/tools-additions.json` with an
*inline* definition (second definition source next to `symroom`; see
[rust-port/mcp-additions.md](rust-port/mcp-additions.md)), handled by
`crates/symdesk-cli/src/mcp/paperless_tool.rs`. It runs the importer of
`symdesk paperless migrate` in-process: the same pipeline builder
(`paperless_cli::migrate_pipeline`) and the same `symdesk_ingest::paperless_run::run`.
No shelling out, no copy of the logic.

Arguments: `since` (`YYYY-MM-DD`), `limit`, `ids` (array of integers or a
comma-separated string), `preserve_storage_paths`, `dry_run`. Result:
`{"status":"success","imported":N,"skipped":N,"failed":N,"total":N}`, plus
`selected_ids` (bounded runs), `audit` and `warnings` when present, like the legacy
tool.

**Credential and endpoint are not arguments.** The legacy tool took `base_url` and
`token` from the call. An agent that chooses both can send any secret the server
can resolve to a host of its choosing, so the server decides:

- **Instance URL:** `SYMINGEST_PAPERLESS_BASE_URL` / the symingest config files /
  `PAPERLESS_URL`. A `base_url` argument is accepted only when it names that same
  instance; anything else is refused before a request is made.
- **Token:** a secret reference (`env://NAME`, `symvault://path`,
  `keychain://service/account`) named by the server environment variable
  `SYMDESK_PAPERLESS_TOKEN_REF` (default `env://PAPERLESS_TOKEN`), resolved by the
  shared secret-reference resolver (`symdesk_ingest::secretref`, the one IMAP
  accounts use). A `token` argument, raw or a reference, is refused and never
  echoed. The resolved value is used once; it is in no result, error or log.
- **Locations:** the server's vault (`--vault` or configuration), archive and
  document store. `vault_path`, `archive_path`, `db_path` and `report_path` are
  refused (a silent fallback to another vault would be worse than an error).
  `symdesk paperless migrate --help` remains the way to get a migration report.

Register it as, for example:

```bash
SYMDESK_PAPERLESS_TOKEN_REF=symvault://paperless/token \
PAPERLESS_URL=https://paperless.example \
  symdesk --vault ~/Vault mcp --allow-write
```

The importer's progress output is dropped, so stdout carries JSON-RPC frames only
and stderr stays empty. A running import is not cancelled by a client that goes
away; it ends with the call.

## `start_watch` / `stop_watch` (omitted)

Not served, in either mode. Reasons, from the code:

1. **No mechanism to delegate to.** The Rust `Watcher` (`symdesk-ingest/src/watcher.rs`)
   only debounces and *enqueues*. Go's `StartWorker`, the loop that claims queued
   jobs and runs the pipeline, was not ported, and nothing in `symdesk` starts
   either. `symdesk events` does **not** start an ingest watcher (its own header:
   "the Go inbox and mail watchers (ingest, RUST-010) are not started here"). The
   earlier matrix entry pointing `start_watch` at `symdesk events` was wrong and is
   corrected in [MCP-MIGRATION.md](MCP-MIGRATION.md).
2. **A session-scoped watcher would need new product logic** (a worker loop, job
   recovery after an unclean exit, shutdown semantics) that exists nowhere else,
   instead of calling an existing service like every other tool here.
3. **Lifetime mismatch.** An MCP stdio server lives as long as one client session.
   The legacy tools promised background processing; a watch that silently dies with
   the session, or keeps ingesting a directory the agent chose after the agent has
   stopped paying attention, is the wrong contract for an unattended side effect.
   `start_watch` also let the caller pick the directory *and* the vault.

Use instead: ingest per file with `ingest_file` (`desk_ingest`) from the agent, or
`symdesk ingest <file>` / `symdesk consume status` from a script or scheduler for
inbox intake. A persistent inbox service is a product decision (a real worker in
`symdesk serve` or a dedicated command) and would then get its own MCP surface;
until then the two names stay unserved. Tests pin the omission: neither name is
listed, and calling either answers `-32601 Unknown tool` in both modes.

## Tests

`crates/symdesk-cli/tests/mcp_ingest_tools.rs`: process-level (real `symdesk mcp` over
stdio, temporary vault, every test also asserts clean stdout/stderr and exit 0), one
or more tests per tool:

- catalog: all 13 names served or omitted; read-only mode serves only `list_jobs`
  and `list_rules` and refuses the other write tools with `-32601`; annotations.
- per tool: `add_rule`, `delete_rule`, `list_rules`, `ingest_file`, `list_jobs`,
  `retry_job`, `reocr`, `split_pdf`, `merge_pdf`, `rotate_pdf` (the PDF tests run
  the real qpdf when installed and otherwise assert the missing-tool error),
  `import_paperless` (against a loopback fake Paperless: import and resume, dry run,
  `ids`/`limit`/`since`, configured URL and default token reference, unconfigured
  and unresolvable credentials, refused `token`/`base_url`/location arguments,
  no token in any output), `start_watch`, `stop_watch` (absent and refused).

The declared-additions layer is covered by `mcp_additions.rs` (inline definition
rules, literal byte pin of the `import_paperless` definition).
