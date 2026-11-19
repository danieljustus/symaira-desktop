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

Name compatibility is complete for the served tools. The legacy **argument names**
are accepted as synonyms on the alias tools (last column below), so a harness
configured for `symingest` keeps its calls. The **advertised schemas** are the
recorded symdesk ones and stay byte-frozen (`testdata/port/mcp/`); the synonyms
are accepted without being advertised.

The **response envelopes** are symdesk's, not symingest's. They differ for the
tools listed in the next section; clients that parse those answers must read the
symdesk keys.

| `symingest` tool | `symdesk mcp` | `tools/list` | Status | Arguments accepted (current names, then legacy synonyms) |
|---|---|---|---|---|
| `add_rule` | `add_rule` = `desk_rules_add` | `--allow-write` | present (alias) | `pattern`, `kind`, `value`; no change |
| `delete_rule` | `delete_rule` = `desk_rules_delete` | `--allow-write` | present (alias) | `id`, or the legacy `rule_id` (integer) |
| `import_paperless` | `import_paperless` | `--allow-write` | **added** (declared addition) | `since`, `limit`, `ids`, `preserve_storage_paths`, `dry_run`, `deadline_seconds` (new). `base_url`, `token`, `vault_path`, `archive_path`, `db_path`, `report_path` are refused, see below |
| `ingest_file` | `ingest_file` = `desk_ingest` | `--allow-write` | present (alias) | `source_path`, or the legacy `path`; presets `category`, `tags`, `correspondent`, `document_type`; `vault_path` and `archive_path` only when they name the configured vault and archive, otherwise refused |
| `list_jobs` | `list_jobs` = `desk_ingest_jobs` | both modes | present (alias) | the legacy `limit` (a positive value caps the list; absent or 0 lists all jobs). The canonical `desk_ingest_jobs` keeps its first page of 100 |
| `list_rules` | `list_rules` = `desk_rules_list` | both modes | present (alias) | none |
| `merge_pdf` | `merge_pdf` = `desk_merge_pdf` | `--allow-write` | present (alias) | current arguments (legacy not compared): `inputs`, `output`; needs `qpdf` on `PATH` |
| `reocr` | `reocr` = `desk_ingest_reocr` | `--allow-write` | present (alias) | `document_id`, `source`, `archive_path`; the legacy `lang` (Tesseract language, e.g. `deu+eng`) is honoured; `vault_path` must name the configured vault |
| `retry_job` | `retry_job` = `desk_ingest_retry` | `--allow-write` | present (alias) | `id` (string), or the legacy `job_id` (integer) |
| `rotate_pdf` | `rotate_pdf` = `desk_rotate_pdf` | `--allow-write` | present (alias) | current arguments (legacy not compared): `input`, `output`, `degrees`, `pages`; needs `qpdf` |
| `split_pdf` | `split_pdf` = `desk_split_pdf` | `--allow-write` | present (alias) | current arguments (legacy not compared): `input`, `at`, `output_dir`; needs `qpdf` on `PATH` |
| `start_watch` | — | never | **omitted on purpose** | see below |
| `stop_watch` | — | never | **omitted on purpose** | see below |

A legacy key and its symdesk twin given together with different values is a tool
error that names both keys; the same value twice is accepted. An unknown key is
ignored, as before.

The legacy argument lists come from the `symingest` MCP source recovered from git
history (`c4ca325a3:ingest/internal/mcp/mcp.go`, ten tools; the three PDF tools
were registered from a file that is not in that snapshot, so their legacy
arguments are not compared here). In read-only mode every write tool is absent
from `tools/list` and `tools/call` answers `-32601 Unknown tool: <name>`.

### Response envelopes (I5): what differs from `symingest`

The alias names call the same handler as the canonical symdesk tool, so the
answers are symdesk's. Field table, from the handlers in
`crates/symdesk-cli/src/mcp/ingest_tools.rs`:

| Tool | `symingest` answer (Go) | `symdesk mcp` answer | Difference |
|---|---|---|---|
| `ingest_file` | `{status, source, vault_path, archive_path, mime, engine, text_length}`; `status` is `success` or `duplicate` | `{"path": "<vault-relative note path>"}` | No `status`, `source`, `vault_path`, `archive_path`, `mime`, `engine` or `text_length`. `path` is the only field the two share. A duplicate has no separate answer here. |
| `list_jobs` | `{"status": "success", "jobs": [...]}` | a bare JSON array of the job objects | No envelope: the array is the answer. Job objects carry `id`, `document_id`, `status`, `attempts`, `kind`, `source_path`, `last_error` (when set), `created_at`, `updated_at`; not compared field by field with Go's. |
| `retry_job` | `{"status": "success", "message": "job N reset to pending status"}` | `{"status": "ok"}` | `success` becomes `ok`; no `message`. |
| `delete_rule` | `{"status": "success", "message": "rule N deleted successfully"}` | `{"deleted": true, "id": N, "schema_version": 1}` | No `status` or `message`; `deleted` and `id` instead. |
| `add_rule` | `{"status": "success", "rule": {...}}` | `{"rule": {...}, "schema_version": 1}` | No `status`; `schema_version` added. |
| `list_rules` | `{"status": "success", "rules": [...]}` | `{"rules": [...], "schema_version": 1}` | No `status`; `schema_version` added. |
| `reocr` | `{schema_version, status, document_id, job_id, output_path}` | the same keys; `status` is `completed`, `already_running` or `failed` | None in the success answer. Not-found and missing-original come back as `failed` with `error.code`, as Go does. |
| `import_paperless` | `{status, imported, skipped, failed, total}` (plus `selected_ids`, `audit`, `report_path`) | the same, plus `interrupted` and `reason` when the call stopped early, and `warnings` when present | `report_path` is not served (use `symdesk paperless migrate` for a report). |

`status: "success"` with `failed > 0` is kept from Go on purpose (M4): a partial
import is reported in the counts, not in the status. A stopped call also answers
`status: "success"`, with `interrupted: true` (see the import section).

## `import_paperless` (added)

Defined in `crates/symdesk-cli/src/mcp/assets/tools-additions.json` with an
*inline* definition (second definition source next to `symroom`; see
[rust-port/mcp-additions.md](rust-port/mcp-additions.md)), handled by
`crates/symdesk-cli/src/mcp/paperless_tool.rs`. It runs the importer of
`symdesk paperless migrate` in-process: the same pipeline builder
(`paperless_cli::migrate_pipeline`) and the same `symdesk_ingest::paperless_run::run`.
No shelling out, no copy of the logic.

Arguments: `since` (`YYYY-MM-DD`, a real calendar day), `limit`, `ids` (array of
integers or a comma-separated string, at most 1000), `preserve_storage_paths`,
`dry_run`, `deadline_seconds`. Result:
`{"status":"success","imported":N,"skipped":N,"failed":N,"total":N}`, plus
`selected_ids` (bounded runs), `audit` and `warnings` when present.

**Bounded runtime (I1).** A call ends at its deadline. `deadline_seconds` is an
integer from 1 to 21600; absent or 0 means the default of 3600 seconds, and a larger
or negative value is a tool error. When the deadline is reached, or when the server
is cancelled (a write failed or the input could not be read), the answer is a
success with the counts of what was imported so far, `"interrupted": true` and
`"reason": "deadline"` or `"reason": "cancelled"`. The client checks the stop flag
between pages of a listing, the importer between documents; a download in progress
finishes or is cut off by its own bound (below).

A rerun is idempotent: documents the earlier run recorded as imported are skipped
(`skipped`), so the second call completes the import. A clean end of the input
(EOF) does not cancel a running call: the server waits for it, and the deadline is
what bounds it. A closed stdout ends the process by `SIGPIPE`, as Go does, so the
import stops with it; the documents recorded before that stay recorded.

**Credential and endpoint are not arguments.** The legacy tool took `base_url` and
`token` from the call. An agent that chooses both can send any secret the server
can resolve to a host of its choosing, so the server decides:

- **Instance URL:** `SYMINGEST_PAPERLESS_BASE_URL` / the symingest config files /
  `PAPERLESS_URL`. A `base_url` argument is accepted only when it names that same
  instance; anything else is refused before a request is made. Keys are matched
  case-insensitively, so `TOKEN` is refused like `token`.
- **Next links (I2):** a `next` link the instance returns must have the same scheme,
  host and port as the configured URL (the port is set to the configured one).
  Anything else stops the import with an error before the link is requested, so the
  token is never sent to another origin. The client also pins ureq's
  `RedirectAuthHeaders::Never`, so a redirect does not carry the token either.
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

**Downloads (I3).** A document download has an overall bound of 600 seconds,
body included (`DOWNLOAD_TIMEOUT` in `symdesk-ingest/src/paperless.rs`); the JSON
requests keep their 30-second overall bound. An overall bound was chosen over a
minimum transfer rate: a large original on a slow link can finish, and a stalled
body cannot hold the call past 600 seconds.

**Temporary files (M6).** The downloaded original is written to a temporary file
under the system temporary directory (`std::env::temp_dir()`, i.e. `TMPDIR`; outside
the vault), named `symingest-import-<stamp><ext>`, created with mode 0600 and removed
when the import of that document ends (a guard removes it on drop). The CLI
`paperless migrate` does the same.
The "writes stay inside the vault" rule has this exception.

**Output (M1).** Stdout carries only JSON-RPC frames; diagnostics go to stderr.
The importer's progress output is dropped in the MCP call. Other components (OCR,
file-type detection) may still write diagnostics to stderr.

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

M7 (a tool error naming this note instead of `-32601` for these two names) was
considered and not done: it would give two omitted names an answer that the
no-input surface rules do not otherwise allow.

## Tests

`crates/symdesk-cli/tests/mcp_ingest_tools.rs`: process-level (real `symdesk mcp`
over stdio, temporary vault; every test asserts clean stdout and exit 0), one or
more tests per tool:

- catalog: all 13 names served or omitted; read-only mode serves only `list_jobs`
  and `list_rules` and refuses the other write tools with `-32601`; annotations.
- legacy argument names end to end (`legacy_*`): `path`, `job_id`, `rule_id`,
  `limit`, `lang`, `vault_path`; the presets; a disagreeing pair is a tool error.
- per tool: `add_rule`, `delete_rule`, `list_rules`, `ingest_file`, `list_jobs`,
  `retry_job`, `reocr`, `split_pdf`, `merge_pdf`, `rotate_pdf` (the PDF tests run
  the real qpdf when installed and otherwise assert the missing-tool error),
  `import_paperless` (against a loopback fake Paperless: import and resume, dry run,
  `ids`/`limit`/`since`, configured URL and default token reference, unconfigured
  and unresolvable credentials, refused `token`/`base_url`/location arguments in any
  case, no token in any output, deadline and rerun, the deadline cap, the `ids` cap,
  a `next` link to another host), `start_watch`, `stop_watch` (absent and refused).

`crates/symdesk-cli/tests/paperless_client_bounds.rs`: the shared client against
loopback fakes: `next` links on another host or scheme are not followed and carry
no token; the CLI `paperless migrate` refuses the same link; a trickling download
is cut off by its bound.

The declared-additions layer is covered by `mcp_additions.rs` (inline definition
rules, literal byte pin of the `import_paperless` definition).
