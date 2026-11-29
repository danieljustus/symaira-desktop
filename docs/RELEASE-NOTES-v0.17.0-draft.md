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
| `$XDG_DATA_HOME/symdesk/` | `$XDG_DATA_HOME/symaira/` | Copied once; derived sidecar indexes may be rebuilt instead |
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
mechanism copies (never moves) the old directories into the new ones. The copy
finishes before the command reads or writes state; a second process waits on
the lock instead of creating roots that would defeat the copy.

- SHA-256 manifest over the staged tree, verified before publication; the
  staged tree is removed after a successful commit (no second full copy is
  retained);
- per-layout marker at `$XDG_STATE_HOME/symaira/cutover-backups/symaira-layout.json`
  with `roots_copied` and `roots_skipped_preexisting`; `state: "copied"` is
  written only when every root was copied or was already present before the
  migration started;
- an advisory lock plus a resumable `.<app>-resume.partial` tree, so an
  interrupted copy completes on the next run; temporary publish trees are
  removed on failure;
- WAL-mode SQLite databases (`*.db`, `*.db-wal`, `*.db-shm`) are copied as one
  group and the group is retried if a checkpoint changes it mid-copy;
- if a new directory already existed before the copy, it wins: no merge, no
  overwrite, and the leftover old directory is reported by `symaira doctor`
  (also in `--json` as `legacy_state`);
- if the copy fails, the command warns on stderr and continues on the old
  paths for that run with the legacy directory untouched; `doctor` stays
  usable and the copy is retried next time;
- commands that never need state (`help`, `version`, `completion`) do not
  trigger a copy. `SYMAIRA_CUTOVER_BACKUP=off` only disables the older
  pre-Rust **backup**; it never skips this layout migration.

## Environment variables

User-facing variables gained new names. The new name wins when both are set;
the old name is a fallback through v0.17.x. A direct `symaira` invocation
prints **one** stderr line listing all legacy variables used; an alias call
prints its single alias-deprecation line instead. Informational commands
(`help`, `version`, `completion`) print neither. Nothing is written to MCP
stdout.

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
`SYMBRAIN_RAW_RELATIVE_CHILD`, `SYMBRAIN_RELEASE_BASE_URL` and
`SYMBRAIN_GO_BINARY`. Aliased variables still accept the old spelling as a
fallback in the unified binary.

## Rollback

1. Stay on or go back to v0.16.x. It reads the old XDG directories and old
   environment names; they were copied, never moved, so they still exist.
2. Do **not** delete the old directories after installing v0.17.0. Any document
   changes made after the switch live only in the new locations; v0.16.x will
   not see them. Copy them back deliberately before rolling back.
3. To undo a new-state experiment, copy the new state back over the old paths
   (new state wins; this is a deliberate overwrite, not a merge). With the
   same XDG roots used by v0.17.0:

   ```sh
   cp -Rp "${XDG_CONFIG_HOME:-$HOME/.config}/symaira/." "${XDG_CONFIG_HOME:-$HOME/.config}/symdesk/"
   cp -Rp "${XDG_DATA_HOME:-$HOME/.local/share}/symaira/." "${XDG_DATA_HOME:-$HOME/.local/share}/symdesk/"
   cp -Rp "${XDG_CONFIG_HOME:-$HOME/.config}/symaira/agents/." "${XDG_CONFIG_HOME:-$HOME/.config}/symbrain/"
   cp -Rp "${XDG_DATA_HOME:-$HOME/.local/share}/symaira/agents/." "${XDG_DATA_HOME:-$HOME/.local/share}/symbrain/"
   ```

   Stop all running v0.17.0 commands first (especially `symaira mcp`, `serve`
   and `agents mcp`) so the WAL groups are not being written. Compare with
   `diff -r` afterwards. The migration marker
   `$XDG_STATE_HOME/symaira/cutover-backups/symaira-layout.json` records which
   roots were copied and which were skipped because they already existed.
4. Aliases disappear in v0.18.0: update scripts to `symaira` and
   `symaira agents` before upgrading.

## Upgrading a Homebrew-installed SymDesk app (manual step required)

The app bundle id changes to `com.symaira` and the cask token changes from
`symdesk-app` to `symaira-app`. Homebrew does **not** treat those as one cask:
users with the old cask installed must migrate manually, or they will keep the
old app and never see v0.17.0 through `brew upgrade`.

```sh
brew uninstall --cask symdesk-app
brew install --cask danieljustus/tap/symaira-app
```

The alternative is a direct download of
`Symaira-<version>-macos.dmg` from the v0.17.0 GitHub Release.

The old in-app updater checks `https://github.com/danieljustus/symaira-desktop`
with its baked-in constant and only accepts `Symaira-<version>.zip`; it will
**not** offer v0.17.0 (the bundle id change would turn the in-place update into
a different app). Use one of the two manual paths above instead. The CLI
formula rename (`symdesk` → `symaira`) is covered by `formula_renames.json` and
happens automatically with `brew upgrade`; only the cask needs manual action.

## Tap-side follow-up (not done in this repository)

The Homebrew tap must rename its formula token from `symdesk` to `symaira` and
add `formula_renames.json` mapping `symdesk → symaira` so existing installations
upgrade instead of installing twice. The `symaira` formula installs a
`bin/symbrain` alias symlink while the disabled `symbrain.rb` compatibility stub
no longer installs a binary; the rendered formula declares
`link_overwrite "bin/symbrain"` and `link_overwrite "bin/symdesk"` so leftover
links from the old formulae do not block linking. The old `symbrain` and
`symbrowse` tap Formula files must stay as `disable!` stubs — the desktop release
writer only publishes `Formula/symaira.rb`. The cask rename needs
`cask_renames.json` in the tap CI copy list. The tap repository is deliberately
not edited here. The formula rendered by this repository already includes the
old alias test lines.

## Verification

See `Dev/evidence/symaira/umbau-2026-11/n2b/README.md` for TDD red/green logs,
the committed HEAD and per-gate results.
