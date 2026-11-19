# MCP additions: tools the Go oracle never had

Same rule as [cli-additions.md](cli-additions.md), applied to `symdesk mcp`.

## Rule

- The Go recordings are history, never edited or regenerated:
  `testdata/port/mcp/*.json` (incl. `symdesk-tools.json`, 57 tools) and the source
  catalogs `src/mcp/assets/tools-read-only.json` (29) / `tools-read-write.json` (57).
- New tools are declared in one reviewed table next to the product code,
  `crates/symdesk-cli/src/mcp/assets/tools-additions.json`. `tools/list` is
  `recorded catalog + declared additions` (`src/mcp/additions.rs`).
- Product decision: users register ONE server, `symdesk mcp`. The 8 journal tools
  (`room_*`) are the first additions. `symdesk room mcp` is unchanged.

## The table

Per entry: `name`, `mode` (`read-only` | `write`), `definition`, one of two sources:

- `{"source":"symroom"}`: description and input schema are not copied, they come
  from the linked journal library (`symroom_cli::mcp_tool_definitions()`), one
  source. The table adds the reviewed mode.
- `{"source":"inline","description":...,"input_schema":{...}}` (desktop#1400): the
  tool's handler lives in `symdesk-cli` and its text is reviewed in the table
  itself. Rules enforced by `check`: mode `write` only (a tool that does not change
  anything has no reason to be inline today), non-empty description, an object
  schema, and a name the journal does not also serve. Calls are routed by
  `additions::is_journal_tool` (journal library) or, for inline tools, to
  `call_inline_addition` in `src/mcp.rs`. `import_paperless` is the first. `tests/mcp_additions.rs` pins: table and library agree (names, order,
mode = the library's `mutates` flag); no name shadows a recorded tool or one of the
aliases the recorded dispatch accepts (`RECORDED_ALIASES`, kept complete by a unit
test that scans the dispatch sources); shadowing, duplicate, unknown-source and
approval-named (`approve`, `grant`, `decide`) entries are rejected. All nine added
definitions are pinned as literal bytes in the test (the eight journal tools equal the
Go `symroom-tools` recording; `import_paperless` is the reviewed inline text).

## tools/list composition

1. The composed list is `recorded[..len-2] + "," + added tools + "]}"`: every
   recorded byte before the closing `]}` is kept, in order and in key order.
2. Added tools are appended after the recorded ones (read-only: after tool 29,
   read-write: after tool 57), in table order. Positions of recorded tools never
   move; alphabetical merging would splice into a recorded array. Added tools are
   rendered in the recorded convention: sorted keys (`annotations`, `description`,
   `inputSchema`, `name`), compact, same `go_escape_json` pass as the response.
3. Framing: the body is composed first; `Content-Length` (framed) or the newline
   (line) is computed from the final body, as for every response. No recorded
   length is reused.
4. Annotations follow the recorded catalog: reads `{"readOnlyHint":true}`, mutating
   tools `{}`. No `destructiveHint`: the journal is append-only.

## Modes

`symdesk mcp` is read-only unless `--allow-write`. `read-only` additions are listed
and callable in both modes, `write` additions only with `--allow-write`; otherwise
`tools/call` answers `-32601 Unknown tool: <name>`, like every recorded write tool.
Verified from the code: `room_status`, `room_journal_tail`, `room_artifact_list` and
`room_run_wait` only read (wait polls the journal); `room_note_post`,
`room_artifact_link`, `room_run_request`, `room_checkpoint_request` append a signed
event. `tests/mcp_room_tools.rs` snapshots the room directory around each call.

## tools/call routing

`dispatch_tool_call` first applies all recorded checks (a recorded name always
wins), then admits table tools and calls `symroom_cli::call_mcp_tool` in-process.
`symdesk room mcp`'s `call` was split into decode + `run_tool`; the handler code is
shared, so result bytes equal `symdesk room mcp` for the same call (tested for
reads and writes; random event ids are masked). Internal errors map to `-32603`.

`symdesk mcp` has no `-room`/`-identity` flags (frozen command tree, no new flags):
room directory `$SYMROOM_ROOM_DIR` else `.`, artifact root = room directory,
identity = the journal's default chain (`SYMROOM_DEFAULT_IDENTITY`, `.symroom.toml`,
global config), loaded on the first successful write call after the RUST-018
identity backup gate and then kept for the server's lifetime (at most one
`symvault get`; a failed load is not remembered, so fixing the identity needs no
restart; rotating it needs one). A missing identity is a tool error of that call, not a startup failure
(`symdesk mcp` keeps serving its other tools; `symdesk room mcp` still fails fast).

**Room rule.** The default room directory is the server's working directory, which
the launcher rarely chooses on purpose (`$HOME`, a vault). Every mutating room tool
in `symdesk mcp` therefore first reads the room's `room.toml` (the function the
handlers use) and, when the directory is not an initialized room, fails with a tool
error `not a room: ...; set SYMROOM_ROOM_DIR` and writes nothing: no `journal/`
directory, no event, no artifact path or hash. Before this rule `room_artifact_link`
alone skipped the room check and would have signed the path and SHA-256 of any file
under the working directory into a new `./journal/`. The check runs before the
identity is loaded. Register `symdesk mcp` with `SYMROOM_ROOM_DIR` set when journal
tools are wanted. `symdesk room mcp` is unchanged: its room is the explicit `--room`
flag, and the recorded Go behaviour (`mutation_no_room` in
`testdata/port/room/mcp-mutations.json`, frozen) lets `room_artifact_link` sign into a
directory without `room.toml`; note, run and checkpoint already refuse there. Tested
by `write_tools_change_nothing_in_a_directory_that_is_not_a_room` (all four write
tools, empty and populated directory, room by variable and by working directory,
byte-for-byte listing before and after) and the `room mcp` counterpart.

Signing, observer-role refusal and approval state stay in the library. No added tool
grants an approval; `room_run_request` requests, `room_run_wait` waits. The agentic
loop (`agent_catalog`) still sees the recorded read-only catalog only.

## Not supported

Editing, renaming, reordering or hiding a recorded tool; sources other than
`symroom`; per-call room/identity switches; the room server's `instructions` string
(the recorded `initialize` is pinned and has none); cancelling `room_run_wait`.
A clean end of input does not cancel it: the server drains in-flight calls, so a
client that closes stdin during a long `timeout_seconds` keeps the process alive
until the wait ends (as `symdesk room mcp` does). Only a failed write to the
client or a fatal read error cancels in-flight calls. Clients that need a prompt
exit should pass a short `timeout_seconds` and poll.

## Add a tool

Expose definition and call through the owning crate's public API; add an entry to
`tools-additions.json`; add it to `DECLARED` in `tests/mcp_additions.rs`; update
this note.

## Test changes

- `mcp_surface.rs`, `mcp_protocol.rs`, `mcp_representative.rs` pass the recorded
  expectation through `tests/support/mcp_additions.rs` (appends the declared tools
  to a recorded full catalog). Exact rewrites asserted: surface 4 of 4; protocol 3
  of 334 (`method-id-17`, `method-null-id-17`, `line-five-mixed`); representative
  1 of 23 (`tools-list-line`). Everything else stays byte-strict, counts unchanged.
- Unit tests `src/mcp.rs`, `src/mcp/pdf_tests.rs`: 29/57 + declared additions.
- `corekit_mcp_compare.rs` compares CoreKit with the recording, not the product:
  unchanged.
- `mcp_protocol.rs` pins the transcript's 334 cases exactly.
- New unpinned: `mcp_additions.rs`, `mcp_room_tools.rs`, `mcp_ingest_tools.rs`, `mcp_no_input_surface.rs`
  (also in `mcp-conformance`; unix-only like the crate's other process tests, since
  Windows is not a supported platform). `mcp_no_input_surface.rs` has two tiers:
  tool names against generic stems (`record`, `capture`, `transcri`, `screen`, ...;
  no current tool matches, the exceptions table is empty) and names, descriptions and
  property names against compound words; the command tree may not contain
  `record*`, `capture*`, `dictat*` or `transcri*` words at any depth. `frozen-contract.json`, `frozen_contract.py`,
  `provenance.json`: unchanged.

## Issue #1400 (ingest tools)

The 13 tools of the retired `symingest mcp`. Measured on this build: without
`--allow-write` four are listed (`list_jobs`, `list_rules` and the canonical
`desk_ingest_jobs`, `desk_rules_list`), which is what the issue saw; with it, ten of
the thirteen names are served (all in the recorded read-write catalog or accepted by
its dispatch). The three missing names:

- `import_paperless`: **added**, inline definition, write mode. Runs the importer of
  `symdesk paperless migrate` in-process. The endpoint and the token reference come
  from the server configuration, never from the call (a tool whose arguments chose
  both could send any resolvable secret to any host); a `token` argument and the
  location overrides (`vault_path`, `archive_path`, `db_path`, `report_path`) are
  refused. The call is bounded by `deadline_seconds` (default 3600, at most 21600) and
  by server cancellation; a stopped call answers `interrupted` and `reason`, and a rerun
  resumes. Details and tests: [../mcp-ingest-migration.md](../mcp-ingest-migration.md).
- `start_watch`, `stop_watch`: **omitted on purpose.** `watcher::Watcher` only
  enqueues; Go's job-worker loop was not ported and no `symdesk` command runs it
  (`symdesk events` does not start the ingest watcher), so an MCP watch would need new
  product logic with a session-length lifetime. Both are tested absent and refused in
  both modes.
