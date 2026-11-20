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
| `list_jobs` | `list_jobs` = `desk_ingest_jobs` | both modes | present (alias) | the legacy `limit` (a positive value caps the list; absent, `null`, 0 or a negative value lists all jobs; a value that is neither an integer nor `null` is a tool error, as in Go, e.g. `json: cannot unmarshal string into Go struct field .limit of type int`). The canonical `desk_ingest_jobs` takes no arguments and keeps its first page of 100. An earlier symdesk build ignored `limit` and answered the first 100 jobs. |
| `list_rules` | `list_rules` = `desk_rules_list` | both modes | present (alias) | none |
| `merge_pdf` | `merge_pdf` = `desk_merge_pdf` | `--allow-write` | present (alias) | `inputs` or the legacy `input_paths` (at least two); `output` or the legacy `output_path`; the legacy `ingest`; a call with a legacy name keeps its paths in the vault; needs `qpdf` on `PATH` |
| `reocr` | `reocr` = `desk_ingest_reocr` | `--allow-write` | present (alias) | `document_id`, `source`, `archive_path`; the legacy `lang` (Tesseract language, e.g. `deu+eng`) is honoured; `vault_path` must name the configured vault |
| `retry_job` | `retry_job` = `desk_ingest_retry` | `--allow-write` | present (alias) | `id` (string), or the legacy `job_id` (integer) |
| `rotate_pdf` | `rotate_pdf` = `desk_rotate_pdf` | `--allow-write` | present (alias) | `input` or the legacy `input_path`; `output` or the legacy `output_path`; `degrees`, `pages`; the legacy `ingest`; a call with a legacy name keeps its paths in the vault; needs `qpdf` |
| `split_pdf` | `split_pdf` = `desk_split_pdf` | `--allow-write` | present (alias) | `input` or the legacy `input_path`; `at` or the legacy `split_at`; `output_dir` (a legacy call without it writes `<input>.parts`); the legacy `ingest`; a call with a legacy name keeps its paths in the vault; needs `pdfinfo` and `qpdf` on `PATH` |
| `start_watch` | — | never | **omitted on purpose** | see below |
| `stop_watch` | — | never | **omitted on purpose** | see below |

A legacy key and its symdesk twin given together with different values is a tool
error that names both keys; the same value twice is accepted. An unknown key is
ignored, as before.

The legacy argument lists come from the `symingest` MCP source recovered from git
history (`c4ca325a3:ingest/internal/mcp/mcp.go`, ten tools). The three PDF tools are
registered in `ingest/internal/mcp/pdf_tools.go`, recovered from
`197b49d1a^:ingest/internal/mcp/pdf_tools.go` (copy with the schemas:
`evidence/symaira/umbau-2026-11/d7/go-pdf_tools.go.txt`). In read-only mode every
write tool is absent from `tools/list` and `tools/call` answers
`-32601 Unknown tool: <name>`.

**PDF names (deliberate divergence from Go).** Go accepted any path for the PDF tools.
Here the containment follows the tool that was called:

- a legacy tool name (`split_pdf`, `merge_pdf`, `rotate_pdf`) keeps its input and output
  inside the configured vault whatever argument names the call uses, so `split_pdf` with
  the symdesk names `input`, `at` and `output_dir` is refused outside it;
- a canonical name (`desk_split_pdf`, `desk_merge_pdf`, `desk_rotate_pdf`) with only the
  symdesk names is not restricted, as before: the symdesk tools never had the vault rule;
- a canonical name that uses a legacy argument name (`input_path`, `split_at`,
  `input_paths`, `output_path`, the flag `ingest`) keeps its paths in the vault, as before.

A refused path gets a tool error (`isError: true`) with this text, where `<path>` is the
argument as sent and `<vault>` the configured vault:

```
<path> must be inside the configured vault (<vault>): the PDF tools read and write only there
```

A link inside the vault that leads out is refused the same way, because the location is
judged after links are followed, and `..` is resolved before the check (`vault/../x` is
outside). Nothing is written when the call is refused.

The check compares path components literally. On a case-insensitive volume (the macOS
default), a path that spells the vault directory in another case (`/Vault/x` for the vault
`/vault`) is refused although it names the same directory. That fails closed and is not tested
(a link case and the `..` case are); use the vault's own spelling.

Without `output_dir`, a `split_pdf` call by the legacy tool name, or by a canonical name
that uses a legacy argument name, writes `<input without extension>.parts`, the same
directory as Go's default. The default is a sibling of the input, so it stays inside
the vault whenever the input does. `default_parts_dir` is pinned by the unit test
`legacy_default_parts_dir_matches_go_input_without_extension` for a dot in a directory, a
leading dot, a double extension, and `..` and `//` in the path.

**Argument errors.** A missing argument is refused with symdesk's text: `input, at and
output_dir are required` (split), `at least two input PDFs are required` and `output is
required` (merge), `input and output are required` (rotate). Go names its own keys:
`input_path and split_at are required`, `input_paths must contain at least two PDFs and
output_path is required`, `input_path and output_path are required`. The refusal is the
same; only the wording differs.

The Go tool definitions of the three PDF tools (names, descriptions, input schemas and
the verbatim registrations, from `197b49d1a^`) are in
`evidence/symaira/umbau-2026-11/d7/symingest-mcp-pdf.go.txt`.

### Response envelopes: what differs from `symingest`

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
| `split_pdf`, `merge_pdf`, `rotate_pdf` | `{status, output_paths, ingested_paths}`; `ingested_paths` is `[]` without `ingest` | `{"parts": [...]}` (split) or `{"output": "..."}` (merge, rotate); `ingested_paths` only with `ingest: true` | No `status` and no `output_paths`; the answer names the outputs under the symdesk keys. |
| `import_paperless` | `{status, imported, skipped, failed, total}` (plus `selected_ids`, `audit`, `report_path`) | the same, plus `interrupted` and `reason` when the call stopped early, and `warnings` when present | `report_path` is not served (use `symdesk paperless migrate` for a report). |

`status: "success"` with `failed > 0` is kept from Go on purpose: a partial
import is reported in the counts, not in the status. A stopped call also answers
`status: "success"`, with `interrupted: true` (see the import section).

Answers to concurrent `tools/call` requests may arrive in a different order from the
requests. Each answer carries the `id` of its request, and clients match answers to
requests by `id`, as JSON-RPC 2.0 specifies.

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

**Bounded runtime.** A call has a deadline. `deadline_seconds` is an integer from 1 to
21600; absent or 0 means the default of 3600 seconds (`DEFAULT_DEADLINE_SECONDS`), and a
larger or negative value is a tool error. The deadline is checked between the pages of a
listing and between documents. A document already under way is not interrupted: it
finishes, its download bounded at 600 seconds, body included (`DOWNLOAD_TIMEOUT`), and
and its OCR bounded at the time left to the deadline, but at least 60 seconds (`OCR_FLOOR`)
and at most 600 seconds (`OCR_CEILING`). The bound holds for tesseract and for the Ollama
vision engine alike. A vision request waits no longer than that bound (and no longer than
the engine's five-minute default); a request cut off at the deadline leaves no time for the
tesseract fallback, so that document fails. So a document that starts before the deadline
can end up to 660 seconds after it: 600 seconds of download and the 60-second OCR floor.
A cancel (the server stops, or the call is cancelled) does not abort a vision request
already sent: the Ollama client has no abort, so the call waits for the answer or for the
bound above, at most 300 seconds. It is checked before each request, so no new one starts
after the cancel.
When the call stops early, the answer is a success with the counts of what was imported
so far, `"interrupted": true` and `"reason": "deadline"` or `"reason": "cancelled"` (a
write failed, the input could not be read, or the server cancelled the call). The OCR
bound applies to the MCP import only; `symdesk paperless migrate` keeps its unbounded OCR.

**OCR children.** Each OCR child (tesseract, pdftoppm, sips) runs in a process group of its
own. A timed-out or cancelled OCR, the `worker` command's OCR cancellation included, is
killed together with every process the child started. A helper that leaves that group (for
example with `setsid`) is not waited for past two seconds after the child has gone: the
readers stop waiting and the OCR fails. The CLI `paperless migrate` and `worker` share this
runner and get the same group kill; the CLI OCR stays unbounded.

The group is also killed after a child that ended normally, to take down a helper it left
behind that still holds the output pipes. That kill runs after the child has been reaped, so
it relies on the process group id not being reused within the microseconds in between; the
kill is a no-op for a group that has gone.

**Interrupts.** A terminal's Ctrl-C goes to the foreground process group, and an OCR child
is not in it. So every command that runs OCR handles SIGINT and SIGTERM itself: `symdesk mcp`,
`symdesk paperless migrate`, `symdesk ingest <file>`, `symdesk ingest reocr` and
`symdesk mail fetch`. (Caller inventory, every user of the OCR `Runner` and of
`ocr::run_process`: those five, plus `symdesk worker`, whose recorded behaviour is a
graceful exit 0 that cancels its lease and kills the OCR child, `worker_sigterm_stops_a_running_ocr_child`
in `signals-process.json`, kept as recorded, and `symdesk serve --local-worker`, which runs
the same worker in a thread of the server process; `events`, `sources watch`, the HTTP API
endpoints (`/api/v1/ingest` only queues a job for a worker) and `serve` without
`--local-worker` start no OCR. The `ask --agent` tool runner is read-only and runs no OCR
either.)

`serve --local-worker` ends as recorded, gracefully with exit 0 (the HTTP server's own signal
handling, `serve_sigterm_shuts_down_gracefully` in `signals-process.json`), but its worker thread is
not joined. When the server has stopped, `serve` therefore cancels every OCR run and waits up to
10 seconds for the children to be gone (`LocalWorker::shutdown`, `lifecycle::stop_ocr_children`)
before it returns its exit status. That wait does not count signals (`serve` installs no lifecycle handler; the
server's own signal handling is tokio's), so a second signal does not shorten the (normally
millisecond-long) wait; this was not probed, as the window is too short to hit from a test; a `kill -9` of `serve` leaves the OCR child to finish, like for the other
commands. Real-process tests: `serve_local_worker_sigint_stops_the_ocr_children` and
`serve_local_worker_sigterm_stops_the_ocr_children` in `ocr_shutdown.rs`.
The signal cancels every OCR run of the process (each running child is killed with its
group, none starts), waits up to 10 seconds for the children to be gone, then restores the
default action and raises the same signal again, so the process dies BY SIGINT or SIGTERM
exactly as the Go `symdesk mcp` does (frozen in `testdata/port/cli/signals-process.json`;
an exit status of 128 plus the signal number would be a different outcome; Go has no
handler for the other four commands, so their default death by the signal is the same
outcome). A second SIGINT or SIGTERM during that wait ends it at once: the OCR groups are
killed from the signal thread and the process dies by the second signal.

The watcher does not wait for the command's own work to notice the cancellation: the import
of `paperless migrate` is told to stop (it looks at that flag in `paperless_run.rs`), but the
process dies as soon as no OCR child is left, as a plain `kill` would end it. A half-finished
import step (a download, a temporary file) is abandoned at that point; the residue is the
one the temporary-file section describes, and a rerun skips what was recorded as imported.

Every child started through `ocr::run_process` is covered, `magika` included. SIGKILL
cannot be handled: a `kill -9` of `symdesk` leaves a running OCR child to finish. The
processes that do not go through `run_process` (the vault helper, the barcode `pdftoppm`)
stay in the foreground group; they get a terminal Ctrl-C and are short-lived, but a `kill` of
`symdesk` alone does not reach them.

A child is counted before the shutdown's first cancellation check, so a shutdown that
finds no child left has not missed one that is about to start: either the new run is
counted when the shutdown reads the counter, or it sees the abort flag set before that
and does not start a child.

The second-signal kill (`kill_all_groups`) waits, up to half a second, for a run that has
been counted and has spawned its child but not yet listed the child's group, so that child is
not missed either. Residual: the wait is bounded. A run counts itself before its first
cancellation check and stays counted until its group is listed, which includes the
executable check and the `spawn` itself; if that window stalls for longer than half a second
(not seen in practice: it is microseconds), the second-signal kill proceeds without it and the
run can still start its child afterwards. The mechanism is covered by a unit test (`spawn_listing_tests` in `ocr.rs`); the
interleaving itself cannot be forced from outside the process.

A rerun is idempotent: documents the earlier run recorded as imported are skipped
(`skipped`), so the second call completes the import. A clean end of the input (EOF)
does not cancel a running call: the server waits for it, and the deadline bounds it. A
closed stdout ends the process by `SIGPIPE`, as Go does, so the import stops with it; the
documents recorded before that stay recorded, and the download in progress stays as a
temporary file until the next import removes it (see Temporary files).

**Credential and endpoint are not arguments.** The legacy tool took `base_url` and
`token` from the call. An agent that chooses both can send any secret the server
can resolve to a host of its choosing, so the server decides:

- **Instance URL:** `SYMINGEST_PAPERLESS_BASE_URL` / the symingest config files /
  `PAPERLESS_URL`. A `base_url` argument is accepted only when it names that same
  instance; anything else is refused before a request is made. Keys are matched
  case-insensitively, so `TOKEN` is refused like `token`.
- **Next links:** a `next` link the instance returns must have the same scheme and host
  as the configured URL. Its port is not compared: the configured port replaces the
  link's, as the frozen Go recording `testdata/port/ingest/paperless-http.json` requires.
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

**Downloads.** A document download has an overall bound of 600 seconds, body included
(`DOWNLOAD_TIMEOUT` in `symdesk-ingest/src/paperless.rs`); the JSON requests keep their
30-second overall bound. An overall bound was chosen over a
minimum transfer rate: a large original on a slow link can finish, and a stalled
body cannot hold the call past 600 seconds.

**Temporary files.** The downloaded original is written to a temporary file under the
system temporary directory (`std::env::temp_dir()`, i.e. `TMPDIR`; outside the vault),
named `symingest-import-<digits>.tmp` (renamed to `.tmp.<extension>` once its type is
known), created with mode 0600 and removed when the import of that document ends (a drop
guard removes it). The CLI `paperless migrate` does the same. This is an exception to the
"writes stay inside the vault" rule.

A `SIGPIPE` ends the process without running the drop guards, so a download in progress
can remain. At the start of each MCP import, `sweep_import_residue` removes the residue
that matches that exact name shape, that is a regular file (a symbolic link is neither
followed nor removed), that the current user owns, and that is older than the six-hour
deadline cap. A younger file may belong to an import still running, and a foreign name is
never touched. The sweep runs in the MCP import only; the CLI does not sweep, so a residue
from a CLI run stays until an MCP import runs.

The age is the file's modification time, which the download updates while it writes; it is
not the time of the last read. A CLI `paperless migrate` document whose unbounded OCR runs
for more than six hours after its last write can lose its file to an MCP import that
sweeps at that time. The MCP import's own OCR is bounded (above), so only that CLI case
remains open. Birth time and change time were not used: birth time is the creation time,
and change time moves on any metadata change, so neither measures use better than the
modification time does.

**Vault residue is not swept.** Two atomic writers put temporary files inside the vault,
and the import sweep above covers neither:

| Writer | Temporary name | Where | Used for |
|---|---|---|---|
| `symdesk-vault` `write_atomic` (`mutations.rs`) and `desk_asset_store` (`mcp/write.rs`) | `.symdesk-frontmatter-<pid>-<n>.tmp` | the note's directory; for `desk_asset_store` the `assets/` folder | frontmatter, tag and base rewrites; stored assets |
| `symdesk-ingest` `writer::atomic_write_file` (`writer.rs`) | `<basename>.tmp-<digits>` | the target's directory, e.g. `<note>.md.tmp-<digits>` | notes written by the import pipeline, replaced meeting notes, mail-rule config, watcher error files |

The first name is unambiguous: a dot-prefixed name with this tool's own prefix, and the
pid and counter make it unique. The second is not: it is a visible name with a numeric
suffix that a user file can share, so it is not swept either.

A kill (`SIGKILL`, a crash or power loss) between creating a temporary file and renaming
it leaves that file behind. The final note is not affected: the rename is what publishes
the content, so a note is either the old version or the new one. The leftover holds the
write that was not published, so deleting it discards that pending write and nothing else.
To find and remove leftovers, with no `symdesk` process running (`pgrep -fl symdesk` shows
none):

```
VAULT="/path/to/vault"
find "$VAULT" \( -name '.symdesk-frontmatter-*.tmp' -o -name '*.tmp-[0-9]*' \) -print
# review each path (ls -l, head), then remove only the ones that are leftovers:
rm -- "<path>"
```

Nothing sweeps these automatically. A sweep inside the vault was not added: a sweep would
delete files at scan time while a desktop app may be writing, and the second name cannot
be told apart from a user file. The notes themselves are never half-written. A
kill between the note's rename and the import-state write leaves a note without a state
row; a rerun then writes `<base>-2.md` unless the store's content-hash dedupe catches it.
That dedupe has not been verified.

**Output.** Stdout carries only JSON-RPC frames; diagnostics go to stderr.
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
- `list_jobs` `limit`: a wrong-typed value (string, bool, fraction, integer-valued float,
  array) is a tool error on `list_jobs` and ignored by `desk_ingest_jobs`; `null` lists
  all; no limit lists all jobs (101 queued), `desk_ingest_jobs` the first 100
  (`list_jobs_refuses_a_wrong_typed_limit_and_the_canonical_name_ignores_it`,
  `list_jobs_without_a_limit_lists_every_job_and_the_canonical_name_the_first_hundred`).
- the PDF names (`legacy_pdf_*`, `legacy_split_pdf_*`): `input_path`, `split_at`,
  `input_paths`, `output_path`, `ingest`, the default `<input>.parts` directory, the vault
  containment (including a link inside the vault that leads out and `..`) and the
  disagreeing pairs. A legacy tool name with the symdesk names is contained too
  (`legacy_tool_names_with_symdesk_arguments_*`); a canonical name with symdesk names is
  not (`canonical_pdf_names_keep_their_containment_rules`).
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

`crates/symdesk-cli/src/mcp/serve_tests.rs`: `serve_io`-level tests of an import. A fatal
read error, and separately a non-EPIPE write error, during an import: the import stops at
its next check and answers `interrupted` with `reason: "cancelled"`. The residue of killed
imports is removed at the start of the next import, while links and foreign names stay. An
OCR that never returns is killed at the one-minute floor of the budget, through the real
process runner with a fake `tesseract` on `PATH`. The import takes its endpoint from the
environment, which a unit test cannot set, so each body runs in a child copy of the test
binary.

`crates/symdesk-ingest/tests/mcp_ocr_bound.rs`: the OCR budget of the pipeline (an OCR that
does not return is stopped at its budget) and the budget's bounds (between one and ten
minutes).

`crates/symdesk-ingest/tests/vlm_deadline.rs`: a vision request to a loopback Ollama that
accepts and never answers returns at the two-second deadline of its context.

`crates/symdesk-ingest/tests/ocr_process_group.rs`: a timed-out OCR child whose shell
helper inherits the output pipes leaves no process of its group behind and returns near its
bound; a helper that leaves the group (a `set -m` shell, so no perl is needed and the test
never skips) does not hold the call.

`crates/symdesk-cli/tests/ocr_shutdown.rs`: real `symdesk` processes with a slow fake
`tesseract` on `PATH`; SIGINT and SIGTERM, each, for `mcp`, `paperless migrate`,
`ingest <file>`, `ingest reocr` and `mail fetch` (against the recorded scripted IMAP server).
The process dies by the sent signal, and no wrapper, helper or `sleep` of the OCR child
survives. A second signal during the wait ends it at once.

`crates/symdesk-cli/tests/paperless_client_bounds.rs` also refuses a `next` link on a host
that is equivalent but not identical to the configured one (a trailing dot, the IPv6-mapped
address).

`crates/symdesk-ingest/src/paperless_run.rs` (`residue_tests`): the residue name shape and
the sweep's rules (age, regular file, owner, symbolic links, foreign names).

`crates/symdesk-cli/src/mcp/paperless_tool.rs` (unit tests): a panicking import releases
the call without waiting for the deadline; the default bounds (3600-second default
deadline, 21600-second cap, 600-second download bound) are pinned.

The declared-additions layer is covered by `mcp_additions.rs` (inline definition
rules, literal byte pin of the `import_paperless` definition).
