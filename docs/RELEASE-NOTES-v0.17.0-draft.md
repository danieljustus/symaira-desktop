# Symaira v0.17.0 — release notes draft (N2b)

Status: draft for the v0.17.0 release commit. Version numbers are **not**
changed in this branch; `set_version.py` sets `0.17.0` in the release commit.
The old names (`symdesk`, `symbrain`, `symroom`) stay as hidden aliases for one
release and are removed in v0.18.0.

## What changes for users

- One product name: **Symaira**. The single CLI is `symaira`; `symdesk` and
  `symbrain` remain as hidden aliases that print one deprecation line on stderr
  and otherwise use the same code, layout and environment aliases.
- `symaira mcp` announces `serverInfo.name = "symaira"`, and so does
  `symaira agents mcp`. Tool names and the gateway's `desk` alias are unchanged;
  profiles' `tools_allow` entries therefore keep working.
- `symaira version --json` reports `"tool": "symaira"`.
- The CLI release archive is `symaira_<version>_<os>_<arch>.tar.gz`. It still
  contains `symaira` plus the `symdesk`, `symbrain` and `symroom` alias symlinks,
  so scripts have one release to migrate. The app ZIP/DMG names are handled by
  the parallel app-rename slice.
- `checksums.txt` and the rendered Homebrew formula follow the new archive
  prefix. The formula class is `Symaira`; its `test do` block intentionally
  still exercises the three old-name symlinks and is kept during v0.17.0.

## Configuration, data and cache

| Old location | New location | Rule |
|---|---|---|
| `$XDG_CONFIG_HOME/symdesk/` | `$XDG_CONFIG_HOME/symaira/` | Copied once; config file names unchanged |
| `$XDG_DATA_HOME/symdesk/` | `$XDG_DATA_HOME/symaira/` | Copied once, including derived sidecar indexes |
| `$XDG_CACHE_HOME/symdesk/` | unchanged | Derived cache is not migrated |
| `$XDG_CONFIG_HOME/symbrain/` | `$XDG_CONFIG_HOME/symaira/agents/` | Copied once |
| `$XDG_DATA_HOME/symbrain/` | `$XDG_DATA_HOME/symaira/agents/` | Copied once (memory DB, skills) |
| `~/.symaira/` | unchanged | Managed tool home already uses the new stem |
| In-vault `.symdesk/` | unchanged in v0.17.0 | Vaults sync to older apps; renamed with alias removal in v0.18.0 |

An alias invocation (`symdesk …`, `symbrain …`) is the same binary and therefore
uses the new locations too. The thin `symdesk`, `symbrain` and `symroom` test
binaries are *not* the release binaries: they keep the old locations so frozen
replays and recorded fixtures stay byte-identical.

On the first `symaira` invocation that needs state, the `symaira-cutover`
mechanism copies (never moves) the old directories into the new ones:

- SHA-256 manifest over the staged tree, verified before publication;
- per-layout marker at `$XDG_STATE_HOME/symaira/cutover-backups/symaira-layout.json`;
- an advisory lock plus a resumable `.<app>-resume.partial` tree, so an
  interrupted copy completes on the next run;
- if a new directory already exists, it wins: no merge, no overwrite, and the
  leftover old directory is reported by `symaira doctor` (also in `--json` as
  `legacy_state`);
- commands that never need state (`help`, `version`, `completion`) do not
  trigger a copy.

## Environment variables

User-facing variables gained new names. The new name wins when both are set;
the old name is a fallback through v0.17.x and produces **one** stderr line per
process listing all old variables used. Nothing is written to MCP stdout.

| Old | New |
|---|---|
| `SYMDESK_<NAME>` | `SYMAIRA_<NAME>` |
| `SYMBRAIN_<NAME>` | `SYMAIRA_AGENTS_<NAME>` |

Examples: `SYMDESK_VAULT → SYMAIRA_VAULT`,
`SYMDESK_LLM_API_KEY → SYMAIRA_LLM_API_KEY`,
`SYMDESK_SERVER_TOKEN → SYMAIRA_SERVER_TOKEN`,
`SYMBRAIN_DEFAULT_PROFILE → SYMAIRA_AGENTS_DEFAULT_PROFILE`,
`SYMBRAIN_MEMORY_DB_PATH → SYMAIRA_AGENTS_MEMORY_DB_PATH`,
`SYMBRAIN_AUDIT_ENABLED → SYMAIRA_AGENTS_AUDIT_ENABLED`.

Test, oracle and child-process seams keep their old spellings; they are not
user configuration. This includes `SYMDESK_PORT_*`, `SYMDESK_HISTORY_ORACLE`,
`SYMDESK_INDEX_ENV_LOCK`, `SYMDESK_SERVE_IO_*`, `SYMDESK_STATUS_*`,
`SYMDESK_ARGS_FILE`, `SYMDESK_UPDATE_FIXTURES`, `SYMBRAIN_VERSION`,
`SYMBRAIN_RAW_RELATIVE_CHILD` and `SYMBRAIN_RELEASE_BASE_URL`. Config values
that are *read* from the environment by tests still work via the fallback.

## Rollback

1. Stay on or go back to v0.16.x. It reads the old XDG directories and old
   environment names; they were copied, never moved, so they still exist.
2. Do **not** delete the old directories after installing v0.17.0. Any document
   changes made after the switch live only in the new locations; v0.16.x will
   not see them. Copy them back deliberately before rolling back.
3. To undo a new-state experiment, restore from the verified cutover manifest
   (`$XDG_STATE_HOME/symaira/cutover-backups/symaira-layout.json`, with the
   staged tree alongside it) into the recorded old paths. The same copy
   technique the backups use verifies SHA-256 before it counts as complete.
4. Aliases disappear in v0.18.0: update scripts to `symaira` and
   `symaira agents` before upgrading.

## Tap-side follow-up (not done in this repository)

The Homebrew tap must rename its formula token from `symdesk` to `symaira` and
add `formula_renames.json` mapping `symdesk → symaira` so existing installations
upgrade instead of installing twice. The tap repository is deliberately not
edited here. The formula rendered by this repository already includes the old
alias test lines.

## Verification

See `Dev/evidence/symaira/umbau-2026-11/n2b/README.md` for TDD red/green logs,
the committed HEAD and per-gate results.
