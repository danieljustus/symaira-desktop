# CLI additions: commands the Go oracle never had

## Rule

- The Go recordings under `testdata/port/cli/` (`cobra-help.json`, the command
  tree, the process fixtures) are history. They are never edited or
  regenerated; `make port-contract` fails on any drift.
- New CLI surface is declared in one reviewed file next to the product code,
  `crates/symdesk-cli/assets/cli-additions.json`. Every help document the
  product prints is `recorded document + declared additions`
  (`src/cli_additions.rs`); each addition inserts one list line, all other
  bytes still come from the recording.
- Tests compare the product with the recording *through* the declared
  additions, so drift fails both ways: an undeclared change to a recorded
  document, and a declared addition that changes more than its own line.

## What an addition declares

`parent` (help key of the recorded node: `""` is the root, `meeting` is
`symdesk meeting`), `name`, `group` (heading of the command list in the parent's
document: `Maintenance Commands` at the root, `Available Commands` below it),
`short` (one line) and `help`: `{"source":"symroom"}` (the linked-in journal's
own usage, root `room` only) or `{"source":"text","text":"...\n"}`.

Insertion follows Cobra: alphabetical in the group, name column
`max(11, longest name)` wide, every list in that document re-padded if the new
name is longer. A missing parent or heading, a name already listed in that
document, or a malformed entry is an error (the product panics on first use,
the tests fail first).

Declared today: `room` (root, `Maintenance Commands`, between `retention` and
`sidecar`). `symdesk room <args>` runs before Cobra (`dispatch_room`);
`symdesk help room [words]` runs the same journal usage as
`symdesk room [words] --help`.

Also declared: `meeting available|import|refresh|segments|speakers|speaker` (parent
`meeting`, `Available Commands`; issue #1404). `meeting_import_cli::intercept`
runs before `cobra::front` (after `backup_cli::intercept`), parses
`[global flags] meeting <name> ...` itself, answers `meeting <name> --help` with
the declared text and runs the RUST-018 backup gate before touching state. Any
other `meeting` word still goes to Cobra.

Also declared: `memory` (root group, `Maintenance Commands`, between `meeting` and `recipe`) with `memory status`
(parent `memory`; plan P4). `memory_cli::intercept` runs before `cobra::front`, answers `memory`, `memory --help`,
`memory status [--json|--output ...]` and `memory status --help` itself, and predicts the memory backend the next
memory command will use by running the same selection stopped before the open (no write of any kind: nothing is
migrated, `chmod`ed, created, removed, locked or changed, WAL files included, and the user's database is never opened
with SQLite: the schema is read from a private snapshot copy under `TMPDIR`, at most 512 MiB, removed afterwards;
where no snapshot can be had it reports `unchecked`, conservatively, and the JSON field `schema_check` (`read`,
`too_large`, `changed_during_check`, `not_readable`, `copy_unreadable` or `null`) says why; `schema_action` reports
`none`, `migrate_on_first_use` or `refuse`),
without touching the vault or
running the pre-Rust backup gate. `symdesk doctor` keeps its recorded `symmemory` line and hint
(decision D3).

`meeting speaker` is a group of its own: its entry (parent `meeting`) carries
the group document, and `label`, `merge`, `reset`, `split` are declared with
parent `meeting speaker`. A parent may be a recorded node or the command path of
another addition (`apply` checks both); only recorded nodes get a list line
inserted, an added group lists its subcommands in its own text (a test keeps the
two in step). `find_help` answers with the longest declared path, so
`help meeting speaker label` is the `label` document, not the group's. The four
commands write into the Meet store (`src/meeting_import_cli/speaker.rs`: append
to `speaker_edits.jsonl`, `reset` also `speaker_map.json`, atomically); everything
else under `meeting_import_cli` only reads it.

**Open point (frozen Go behaviour, deliberately not changed):** an unknown
`meeting` subcommand (`symdesk meeting frobnicate`) prints the `meeting` help and
exits 0, as the recorded tree does. Issue #1404 asks for a non-zero exit. That
changes recorded behaviour and needs its own decision; the current behaviour is
pinned by `unknown_meeting_subcommand_keeps_the_frozen_help_with_exit_zero` in
`tests/meeting_import.rs`.

## Flag additions on a recorded command (`serve --memory`)

`assets/cli-additions.json` also has a `flags` list: `{"parent":"serve","name":"memory","usage":"..."}` adds a plain
boolean switch to a recorded command (plan P8). `apply_flags` inserts one line into the `Flags:` list of the parent's
recorded document with Cobra's own layout (sorted by long name; the name column is the longest `--name [type]`, then three
spaces; every line is re-padded if the new name is the longest). The flag is injected into the parsed command tree
(`cobra/tree.rs`) as a hidden flag of its command, so pflag grammar applies (`--memory`, `--memory=false`, repetition,
`--token --memory`), and `clap_arguments` keeps an explicit value. It is **hidden from `__complete`**: the recorded
completion cases stay byte-identical and the flag is not offered by TAB (as for added commands). Only bool flags exist;
a flag may not shadow a recorded one, needs a recorded parent with a `Flags:` list, and is rejected when declared twice.
Documents that carry a declared flag line: `serve` (`serve --help`, `help serve`). Tests: `tests/cli_additions.rs`
(`the_declared_flags_are_exactly_the_reviewed_list`, `declared_flags_never_shadow_a_recorded_flag_and_are_not_offered_by_completion`,
`flag_layout_round_trips_on_every_recorded_document`, `a_declared_flag_is_inserted_sorted_and_repads_a_short_column`,
`malformed_or_shadowing_flag_additions_are_rejected`); `tests/help.rs` and `tests/cobra_parse.rs` expect the `serve`
document with the declared line (8 rewritten help cases instead of 6; 2 cobra_parse tests, case count unchanged), and
`tests/support/http_replay.rs` (the `http_surface` replay) expects the declared line in the three recorded cases that print
`serve --help` (`expect_declared_flags`; the Go fixture `http-surface-process.json` is untouched, case/step counts and the
pinned test count are unchanged).

## Add a root command

1. Implement it; route it before Cobra if the recorded tree would reject it
   (`dispatch_room`, `backup_cli::intercept`).
2. Add the entry to `cli-additions.json`.
3. Add it to `DECLARED` in `tests/cli_additions.rs`: that list is the reviewer's
   view of every new command. The replay tests apply the file themselves.

## Add a subcommand under a recorded node (`symdesk meeting import`)

Same entry with `"parent":"meeting"`, `"group":"Available Commands"` and a
`text` help. That lists it in `symdesk meeting --help` / `help meeting` and
answers `symdesk help meeting import`. The table does not execute anything: the
worker must also intercept `meeting import ...` (including `--help`) before
`cobra::front`, because the recorded tree answers `unknown command "import"`.
`tests/cli_additions.rs` already exercises this insertion on the real
`meeting` document with a synthetic entry.

## The `symaira` layer (N2a)

`assets/cli-additions.json` also has a `symaira` list: additions shown only by
the unified `symaira` binary. `declared()` (the reviewed base list) is what the
frozen `symdesk` test binary prints, so every Go replay stays byte-identical;
`effective_for(true)` adds the unified entries and `help_cli` renders the
recorded documents with the displayed program name substituted.

Declared there: `agents` (root, new `Agent Commands` group, short text
"Agent context and tools: profiles, skills, memory, harnesses, guard and the
MCP gateway (formerly symbrain)"). `new_group: true` is the only case where
`insert` may create a heading: the group goes immediately before Cobra's
`Additional Commands:` list. Every other addition with an unknown group is
still rejected (`tests/cli_additions.rs`). `symaira agents <command> --help`
answers from Brain's own CLI; no Brain help text is copied into the
recording. `symaira --help` is the recorded root document with `symdesk`
replaced by `symaira` and exactly this one extra group.

## Deliberately not supported

- Editing, replacing, renaming, hiding or reordering a recorded command, flag
  or document. An addition only inserts one line into an existing list.
- Aliases, hidden commands, new flags on recorded nodes, new global flags.
- Completion stays frozen. The generated bash/zsh/fish/powershell scripts are
  Cobra's generic dynamic scripts without a single command name, so there is
  nothing to extend (pinned byte for byte). `__complete` keeps replaying the
  2745 recorded cases, and `Did you mean` suggestions are recorded too.
  Consequence: `room` is listed in help but not offered by TAB yet; extending
  `__complete` needs expected values in `cobra_parse` and is a separate decision.
- A `symroom` help source anywhere but the root `room`.

## Test changes

- `tests/help.rs`, `every_command_help_and_completion_match_go_process`: the
  four cases printing the root document or root usage (`--help`, `help`, no
  arguments, `help not-a-command`) and the two printing the `meeting` document
  (`meeting --help`, `help meeting`) expect the recorded text with the additions
  applied; a counter asserts exactly these six were rewritten. The other 418
  cases and the 424/207 counts are unchanged.
- `tests/cobra_parse.rs`, `load()`: the documents behind `@help:<key>` and
  `@root_usage` get the additions applied (110 root-document, 30 root-usage and
  `@help:meeting` cases); literal text of every case, test count and case count are unchanged.
- New `tests/meeting_import.rs` and `tests/fixtures/` (outside the frozen manifest):
  process tests of the five `meeting` commands against a temp vault and Meet store.
- New `tests/cli_additions.rs` (outside the frozen manifest): reviewed list,
  no shadowing, rejection of shadowing/malformed entries, insertion under
  `meeting`, byte identity of every untouched key through the process,
  completion scripts frozen, `help room` equals `room --help`.
- `scripts/rust-port/frozen-contract.json`: unchanged; no pinned command gained
  or lost a test, and no recording changed.
