# Symaira Brain

> **Current product state — source/consumer cutover completed 2026-09-13:** Brain is the primary agent-context/control product and owns the optional Browse, Operate and Scope modules. Their sources are in this repository, direct managed binaries are verified, `symaira-browse` is archived, and Cockpit is tune-only. The separate `symvault` service remains independently usable and its management-UI replacement is still a separate gate. No signed Brain-built module release or package-manager replacement has shipped. See [PB-2026-09-09](docs/adr/0002-product-boundaries.md). From the next release on, every Brain release ships `symbrowse` (and, on macOS, `symoperate` and `symscope`) in the same archive as `symbrain` and finds them next to its own executable before searching `PATH`, so these workers no longer need a separate install.

[![CI](https://github.com/danieljustus/symaira-desktop/actions/workflows/brain-ci.yml/badge.svg)](https://github.com/danieljustus/symaira-desktop/actions/workflows/brain-ci.yml)
[![Release](https://img.shields.io/github/v/release/danieljustus/symaira-desktop?label=Release)](https://github.com/danieljustus/symaira-desktop/releases/latest)
[![Coverage](https://raw.githubusercontent.com/danieljustus/symaira-desktop/coverage-data-brain/badge.svg)](https://github.com/danieljustus/symaira-desktop/tree/coverage-data-brain)
[![License](https://img.shields.io/github/license/danieljustus/symaira-desktop)](LICENSE)
[![Rust](https://img.shields.io/badge/Rust-pinned%20toolchain-DEA584)](rust-toolchain.toml)

![Symaira Brain](docs/assets/social-preview.png)

[Historical doctor capture (August 2026)](assets/symbrain-doctor.svg). This is not a current runtime check.

`symbrain` is the portable agent-context layer for AI coding harnesses. It
exposes the three Symaira *state cores* — credentials, memory/entities, and
the skill catalog — behind one MCP gateway, with one **profile** per harness
connection controlling exactly what that harness is allowed to see.

Memory and skills ship inside this binary (absorbed 2026-08-21); credentials
stay behind the separate `symvault` process on purpose.

Point Claude Code, Cursor, Codex, Antigravity, or opencode at `symbrain` once, and
every one of them talks to the same underlying vault, memory, and skills —
each through its own profile, each seeing only what that profile exposes.

> **Status:** `v0.16.1` released, in active development. Interfaces may
> still change before `v1.0.0`.

## Why symbrain

- **One gateway, three state cores.** Credentials, memory, and the skill
  catalog behind a single MCP surface — one server to wire into a harness,
  not three.
- **Least exposure by profile, not by trust.** Each harness connection is
  bound to a profile that controls what it sees, so a shared or untrusted
  harness never even *sees* a tool that could read a secret.
- **Portable across every major harness.** Register once in Claude Code,
  Cursor, Codex, Antigravity, or opencode and each talks to the same underlying
  cores through its own profile.
- **One binary, in-process.** Memory and skills are compiled in, so there is
  no multi-process dance for the common case; vault stays separate on purpose
  as defense-in-depth alongside credential-service authorization, scoped grants and protected IPC.
- **Composable with the guard layer.** Capability shaping (what an agent can
  see) and conduct policing (what a call is allowed to do) are deliberately
  separate. The guard command set is absorbed as `symbrain guard`
  (decide/scan/doctor/grants) — the retired standalone `symguard` binary
  (ADR 0001, D6) — and its enforcement internals stay out of the brain
  packages (import-direction enforced).

## What symbrain is not

- **Not a convenience bundle — but it is a control point.** Aggregation
  without a policy gain stays out: symbrain is not a comfortable single
  connection so you have fewer entries in your harness config. Pass-through
  whose declared purpose is exposure control and audit is in scope (ADR
  0001, D1) — which harness may see which server, read-only or read-write,
  and who used what tool when. Decision test: if removing the policy layer
  left a still-useful convenience bundle, it is aggregation and stays out;
  if the pass-through is worthless without the policy layer, it is a control
  point. General-purpose tools (web fetch, browser automation, search, etc.)
  are wired directly into the harness by the user unless a profile names them.
- **Not a call-time policy enforcer.** See the boundary table below —
  that job belongs to the guard module, absorbed into this repository
  and dissolved into the root module (`symbrain guard`, ADR 0001 D6).
- **Not a remote memory or credential store.** Memory and skills are
  embedded in-process (absorbed 2026-08-21); credentials stay behind the
  separate `symvault` process on purpose. symbrain brokers the external
  vault and owns the embedded memory + skills stores.
- **Not a general-purpose GUI or desktop shell.** Native SwiftUI apps are
  included as companion dashboards for symbrain's own profiles, harnesses,
  audit log, and setup flows, plus module screens for the three state cores it
  brokers (Memory, Vault, Skills) driven through their own CLIs; the core
  product remains the CLI/MCP gateway.

### macOS credential capability check

The Credentials screen enables value capabilities only after a five-second
suspended-spawn check of the pinned `symvault`. The parent owns and exclusively
waits for/reaps that child, so its PID cannot be reused while a validation
result is still eligible for acceptance. This is why D1/D2 can use a PID-based
Security guest lookup without an audit token. A late result is discarded;
code that also reaps these children would invalidate this design.

The check requires macOS 27's atomically close-on-exec anonymous pipes. On
older macOS versions it leaves the value gate closed rather than using a
pathname or briefly inheritable descriptor; metadata operations do not depend
on this check. This is a value-free status boundary: a static cdhash alone
does not prove the identity of the mapped build. Before resuming a child for
credential access, the value runner evaluates Team, identifier, Apple anchor
and the pinned cdhash together with `SecCodeCheckValidity` on the running
`SecCode` guest. The additional process-path check is not the loaded-image
proof; the runner does not query dynamic attributes on a static-code copy.

Typed unlock for metadata sessions remains available before macOS 27. It
uses the existing static pin, passes the passphrase on stdin only, and
registers the child for the same synchronous quit cleanup. Its private FIFOs
are opened close-on-exec and unlinked before the child starts. This is not a
fallback for releasing credential values.

The clipboard value and detached clearer belong to `symvault`. Both GUI
unlock methods pass the session path reported by `auth status --json`
verbatim, with the explicit profile if supplied. If the selection later
resolves to a different session path, the app asks for a new unlock before
copying. Before dispatch it privately saves the verbatim session path and
profile, the canonical path at dispatch, the owner PID and process start time,
and dispatch time. The canonical path is not used as a CLI argument. If
bound `access status --json` advertises `clipboard_recovery_token`, the marker
also contains a new random token. A valid receipt replaces only that attempt's
token with its copy ID. The app keeps up to eight unsettled attempts, oldest
first. Each writer takes an exclusive lock on a stable sibling lock file,
reloads the store, and atomically replaces only the affected row in the
resulting document. A full queue refuses new copies instead of evicting an
older handle; a new instance can settle eligible entries once the owner exits.

On launch, the app skips attempts whose owner is still live or whose exit
cannot be established. If Vault issued a receipt without starting its clearer,
the owner immediately attempts an exact clear by token, or by receipt ID on
older Vault versions. Recovery passes explicit `--vault` and `--profile`
if recorded; it never uses the newest record or the current default. If the
session path no longer resolves to the recorded canonical path, the app warns
and retains the handle without querying the CLI. A valid clear or
`clipboard_not_ours` settles that entry. A token `copy_not_found` is final only if the query began at least
100 seconds after dispatch (60-second approval timeout, 10-second launch
margin, 30-second TTL). Within the same boot, both wall age and elapsed uptime
must cross the window, so a forward clock change or repeated rapid relaunches
cannot turn an early miss into a settlement.
This is a bounded policy: a child that survives app force-stop and publishes
after 100 seconds can still outlive recovery on an earlier miss. A local path
check cannot prevent alias changes between the check and Vault opening its
ledger, or identify a replacement installed at the same canonical path.

The app warns when recovery is unavailable, including unsupported tokens,
I/O errors and legacy markers without a usable selector, owner or identity.
A non-owner never removes a tokenless attempt without a receipt; those rows
can keep the queue full even after relaunch. Cancelling a pending operation
or quitting does not terminate the detached clearer.
A queue decision records an agent approval or denial; it does not release a
value or verify human presence.

### symbrain vs. the guard layer

Both sit between a harness and its tool servers, but answer a
different question:

| | **symbrain** | **symguard** |
|---|---|---|
| Question | *What is this agent even allowed to see?* | *Is this specific call allowed to happen right now?* |
| Mechanism | Capability shaping: filtered `tools/list`, servers on/off per profile, modes like vault `request_only` | Conduct policing: risk classification, allow/ask/deny/redact per call, human approval, schema pinning, hash-chain audit |
| Scope | Only the Symaira state cores | Any MCP server, any client |
| Timing | At handshake / catalog build | On every tool call |
| Audit | Lightweight JSONL log (who/what/when, redacted) | Tamper-evident audit (hash chain) |

If you need per-call approval, risk classification, or a tamper-evident
audit trail, that is the guard layer's concern (`symbrain guard decide`
and the guard policy engine). symbrain does not implement any of that in
its brain packages.

## Install

The fastest way is Homebrew:

```bash
brew install danieljustus/tap/symbrain
```

Or install from source with Cargo:

```bash
cargo install --locked --git https://github.com/danieljustus/symaira-brain symbrain-cli
```

To build from source instead, see the [Building](#building) section.

## Quickstart

After installing `symbrain`:

```bash
# 1. Create the XDG config/data/cache directories, a default config,
#    and three example profiles ("personal", "restricted", and
#    "foreign-read-only").
symbrain init

# 2. Register symbrain as an MCP server in Claude Code's config, bound
#    to the "personal" profile. --dry-run first if you want to preview
#    the exact change before it touches disk.
symbrain install --harness claude --profile personal --dry-run
symbrain install --harness claude --profile personal

# 3. Verify: symbrain doctor reports whether the environment, the state
#    core binaries, the profiles, and the harness registration all look
#    correct.
symbrain doctor
```

`symbrain doctor` after step 2 confirms the harness is wired up:

```text
✓  claude   installed, profile "personal": ~/.claude.json
```

Restart Claude Code (or reload its MCP connections) and the `symbrain`
server appears with the tools your profile exposes. Every gateway
connection also exposes two symbrain-owned tools that are never filtered
by profile policy: `bootstrap` (call it first — it reports what this
profile exposes and the live tool catalog) and `patterns` (promoted,
recurring tool sequences as read-only context). When the profile enables
`[servers.usage]`, a third gateway-owned tool, `get_ai_usage`, reports AI
subscription/token usage per provider (see `symbrain usage`). See the
[command reference](#command-reference).

Supported `--harness` values: `claude`, `claude-desktop`, `cursor`,
`opencode`, `codex`, `antigravity`. `symbrain uninstall --harness <name>` reverses
step 2 and only ever touches the `symbrain` entry — every other server in
that harness's config is left alone.

`symbrain install` also migrates the harness away from the superseded
standalone cores: MCP entries whose command resolves to `symmemory` or
`symskills` (served in-process since the repo consolidation) are removed
as part of the install — the existing backup restores them for rollback.
Pass `--keep-superseded` to leave them in place; `symbrain doctor` flags
a harness where symbrain and a superseded core are registered side by
side.

## Profile guide

A profile is a TOML file under `~/.config/symbrain/profiles/<name>.toml`
that controls, per state core, whether it's exposed at all and — for vault
and memory — which named **mode** shapes the tool list. `symbrain init`
writes three starting points:

**`personal`** — full access for a trusted, single-user setup:

```toml
[servers.vault]
enabled = true
mode    = "full"

[servers.memory]
enabled = true
mode    = "read_write"

[servers.skills]
enabled = true
```

**`restricted`** — least-privilege, for an untrusted or shared harness
connection:

```toml
[servers.vault]
enabled = true
mode    = "request_only"

[servers.memory]
enabled = true
mode    = "read_only"

[servers.skills]
enabled = true
```

**`foreign-read-only`** — restricted core access plus one foreign (non-core)
server exposed read-only, showing the `tools_read` fallback described below:

```toml
[servers.docs]
enabled    = true
command    = "/usr/local/bin/docs-mcp"   # or: url = "https://..."
access     = "read"
tools_read = ["search", "get"]           # tools you know are read-only
```

The mode is what makes the difference concrete. Run `symbrain profile show
restricted` and the tool list it prints backs up the claim: **a harness
bound to `restricted` can search memory but can never read a secret
directly.**

```text
vault: enabled=true mode=request_only
  effective exposed: generate_password, health, request_credential
  effective hidden:  find_entries, get_entry, get_entry_metadata,
                      set_entry_field, symaira_audit_self, symaira_search,
                      symaira_whoami

memory: enabled=true mode=read_only
  effective exposed: entity_list, entity_resolve, graph_neighbors,
                      memory_get, memory_list, memory_search
  effective hidden:  entity_relate, memory_set
```

`request_only` mode hides every tool that returns a secret value
(`get_entry`, `find_entries`, ...) and exposes only `request_credential` —
the flow where the *user's own* password manager UI supplies the credential
directly to the caller, never through the harness. `read_only` mode on
memory hides `memory_set`/`entity_relate` so a restricted harness can look
things up but never write.

Manage profiles with:

```bash
symbrain profile list                          # every profile + servers summary
symbrain profile show <name>                   # full detail incl. effective tool list
symbrain profile add <name> [--from personal|restricted]
symbrain profile remove <name> [--force]
```

A profile can also be handed to `mcp` as an explicit TOML file — e.g. a
room-local profile checked into a project — without touching the profiles
directory:

```bash
symbrain mcp --profile-file ./room-profile.toml
```

`--profile-file` and `--profile` are mutually exclusive; the file is
loaded verbatim.

For `version`, `sync`, and `profile`, output is explicitly a human-readable
**table by default**. Use the global `--output json` flag (or its `--json`
shorthand) for machine-readable output. The choice is not TTY-sensitive, so
piping a command does not silently change its output format; the output flags
may appear before or after the command's positional arguments.

### Foreign servers: symbrain as a filter, not a gatekeeper

The four cores have a tool universe maintained in this repository, so
symbrain can be a **default-deny gatekeeper** for them: anything not on the
versioned preset list is `Unknown` and excluded. A foreign server (any alias
beyond vault/memory/skills/usage) has no such reference list and none can be
maintained — stretching the preset model over it would produce a permanent
`Unknown` verdict for every tool, i.e. an outage. For foreign servers
symbrain is therefore a **filter**:

```toml
[servers.fig]
enabled   = true
command   = "/usr/local/bin/fig-mcp"   # or: url = "https://..."
access    = "read"                      # "read" or "write" (default: write)
tools_read  = ["search", "get"]        # explicit overrides, win over the
tools_write = ["set", "delete"]        # upstream readOnlyHint annotation
tools_allow = ["search", "get", "set"] # optional narrowing
tools_deny  = ["delete"]               # deny always wins
```

Evaluation order for a foreign server: `enabled` → `access` → `tools_allow` /
`tools_deny`. A tool is classified **reading** when an explicit
`tools_read`/`tools_write` entry names it, else when the upstream server
marks it `readOnlyHint: true`, else it counts as **writing**. `access =
"read"` exposes only reading tools; `access = "write"` exposes reading and
writing tools. The resulting access class and what it was derived from are
recorded per call in the audit log, so an exposure decision can be explained
after the fact. The core aliases are untouched: their mode presets and
default-deny behavior are byte-identical to before.

**`access = "read"` depends on the upstream server telling you which tools
are read-only.** Most MCP servers don't set the `readOnlyHint` annotation,
so without it every tool falls through to the last rule in the precedence
above ("else it counts as writing") — and `access = "read"` then hides
all of them. This isn't a bug in the profile; it's a missing signal from
the server you're filtering. `tools_read` is how you supply that
classification yourself when the upstream hint is absent: list the tools
you know are safe to expose, and `access = "read"` will expose exactly
those. `symbrain init` writes a `foreign-read-only.toml` example profile
showing this pattern, and `symbrain doctor` flags a profile that declares
`access = "read"` with no `tools_read` override, since that combination
typically exposes nothing.

### Browse (optional module)

[PB-2026-09-09](docs/adr/0002-product-boundaries.md) makes Browse an optional Brain
module — Symaira's own MCP server, not a third-party foreign one, but wired
through the same foreign-server mechanism above (`browse` is not one of the
four reserved core aliases). Nothing installs or activates it by default. From the next release on, the `symbrowse` binary ships in the same archive as `symbrain` (the same holds for `symoperate` and `symscope` on macOS); enabling and configuring the module stays explicit:

```bash
symbrain config set modules.browse true   # deprecated: symbrowse ships beside symbrain
symbrain setup                            # never downloads symbrowse or symdesk
```

`modules.browse`, `modules.operate`, `modules.scope` and `setup --modules` are deprecated compatibility settings: when `symbrowse` ships beside `symbrain`, `symbrain setup` and `doctor --fix` use that copy and no longer download it (`setup` prints a note), and `symbrain browse|operate|scope <args>` runs the bundled worker directly. `symbrowse` and `symdesk` are no longer entries of the managed manifest: both ship in this repository's release (Homebrew formulas `symbrain` and `symdesk`), so `symbrain setup` never downloads them. Lookup order for the workers (and `symdesk`) is the copy beside the running `symbrain`, then `PATH`, and only last `~/.symaira/bin`; the single exception is a worker you built with `symbrain setup --from-source`, which stays preferred as long as its provenance sidecar still matches the binary (empty and relative `PATH` entries are ignored). Copies that an older `symbrain setup` left in `~/.symaira/bin` are never deleted: `symbrain doctor` lists them under `superseded managed copies` with the copy that wins and the exact `rm -f` command (JSON: `superseded_cores`), and `symbrain setup` and `symbrain doctor --fix` print one note per leftover copy. See [`migration/managed-core-retirement.md`](migration/managed-core-retirement.md).

Then enable it in a profile like any foreign server:

```toml
[servers.browse]
enabled = true
command = "symbrowse"
args    = ["mcp"]
access  = "write"   # browse tools change page state; "read" is stricter
```

A profile that enables `browse` while `symbrowse` isn't installed degrades
visibly (a warning naming the missing binary on the gateway's stderr) rather
than failing the whole `symbrain mcp` session — every other server the
profile enables still works. Disabling `modules.browse` again does not
remove an already-installed binary or touch profiles that reference it; it
only stops `setup`/`doctor --fix` from reinstalling it.

### Scope (optional module)

Scope (ports, containers, background daemons, local MCP-server health) is the `symscope` worker that ships with `symbrain` (macOS). `symbrain mcp` starts it as `symscope serve` whenever the profile enables `[servers.scope]` and exposes only the tools named in `tools_allow`; `command` and `args` in that entry are not used (`servers.scope.binary_path` overrides the lookup, a missing binary is reported once on stderr and skipped):

```toml
[servers.scope]
enabled     = true
tools_allow = ["scan", "ports_list", "ports_suggest", "mcp_list", "mcp_health", "daemons_list", "conflicts"]
```

All 7 tools (`scan`, `ports_list`, `ports_suggest`, `mcp_list`, `mcp_health`,
`daemons_list`, `conflicts`) are read-only diagnostics by design — Scope
does no writes and starts no probes/watchers on its own; it only inspects
what's already running when a tool is called. Enabling Scope does not
enable Operate or Browse, and never grants privileged writes.

### Operate (optional module — narrow this yourself)

Operate is a materially different risk profile from Browse and Scope: its
20 MCP tools include real input injection (`click`, `type_text`,
`press_keys`, `scroll`, `drag`), app control (`launch_app`, `focus_window`,
`menu_action`), and screen/window content reads (`snapshot`, `query_ui`,
`query_ui_ocr`, `find_ui`, `list_apps`, `list_windows`, `list_displays`).
None declare `readOnlyHint`. **This README does not recommend a profile
that exposes any of those 17** — that needs its own deliberate, documented
security review.

Only 3 tools are metadata-only with no live screen/window content and no
side effects, verified against the Brain-managed binary (not just read from
source): `version`, `permissions_status`, `get_policy`. A profile that wants
Operate available at all today should narrow to exactly those:

```toml
[servers.operate]
enabled     = true
command     = "symoperate"
args        = ["serve"]
access      = "read"
tools_read  = ["version", "permissions_status", "get_policy"]
tools_allow = ["version", "permissions_status", "get_policy"]
```

`symbrain mcp` starts the bundled `symoperate` as `symoperate serve` when the profile enables `[servers.operate]` (like Scope: `command` and `args` are not used, `servers.operate.binary_path` overrides the lookup).

Both `tools_read` (so `access = "read"` doesn't hide them — none carry
`readOnlyHint`) and `tools_allow` (the actual enforcement: the gateway
never registers a tool outside it, confirmed by attempting `list_apps`
against this exact profile and getting `Unknown tool`, not partial data)
are required. **Operate's own policy layer does not independently gate
this** — on a machine where Operate's TCC permissions are already granted
(check with `symoperate doctor`), `tools_allow` above is the *only*
thing standing between a profile and the input/screen tools. Widening it
is a security decision, not a config tweak.

### Document tools: the `desk` alias

`[servers.desk]` exposes Symaira Desktop's document tools through the same gateway. `symbrain mcp` starts the bundled `symdesk mcp` worker when the profile enables `desk`. Like Operate and Scope, enabling `desk` grants no tool: each tool must be listed in `tools_allow` under its gateway-side name.

```toml
[servers.desk]
enabled      = true
vault        = "~/Documents/Vault"   # optional: passed as --vault; a leading ~/ is expanded
call_timeout = 120                   # optional: seconds per call (default 120)
tools_allow  = ["desk_status", "desk_search", "desk_docs"]   # least privilege: list only what the profile needs
```

* **Binary lookup.** The worker is found in this order: the copy beside the running `symbrain` (symlinks resolved), then `PATH` (absolute entries only), then `~/.symaira/bin`. A stale copy in `~/.symaira/bin` never shadows the shipped or the `PATH` copy. The one exception is a worker that `symbrain setup --from-source` built there on purpose, while its provenance sidecar still matches the binary. `binary_path` under `[servers.desk]` in the config overrides the lookup.
* **Universe.** The 65 names of `symdesk mcp`: 33 read-only and 32 write-class (the 29/57 recorded catalog plus the 8 `room_*` additions). The list is pinned in `symbrain-policy` and checked against Desktop's catalog files by a test that reads files only, so a Desktop addition fails until the list is updated. `import_paperless` is not in the universe yet.
* **Drift.** A Desktop universe change needs a NEW oracle-freeze group with its own fixture, the pinned list updated, and `desk_universe_drift_tests.rs` pointed at that group (`DESK_UNIVERSE_GROUP`, `DESK_UNIVERSE_FIXTURE`). The sealed fixture of `desk-universe-oracle` is never edited. A test fails if the constants and the registry disagree.
* **Write tools.** `symdesk` is started with `--allow-write` only when `tools_allow` names a write-class tool that `tools_deny` does not remove. A read-only allowlist never gets a write-capable worker.
* **Unknown entries.** A `tools_allow` entry that names no desk tool (for example the child name `vault_health`, or a typo) exposes nothing. `symbrain mcp` prints one warning per such name on stderr and runs on.
* **`vault_health` is `desk_vault_health`** in the gateway. The credential vault keeps `vault_health`, so both can be enabled at once. The worker itself is unchanged.
* **`desk_related` follows memory.** It reads the entity graph, so it is listed and callable only while `[servers.memory]` serves `entity_list` and `graph_neighbors` for the profile. Otherwise it is hidden and calls to it are refused.
* **Timeouts.** Document tools can run for minutes (`desk_ask` with a local model, ingest, PDF). Every backend's `call_timeout` is set per alias; the default is 120 s for `desk` and 30 s for the other backends. A timed-out call is returned as a tool error and is not retried.
* **Environment and stderr.** The worker inherits the gateway's environment, and its stderr goes to the harness's stderr, as for the other backends. Its stdout is a pipe, so it cannot write into the MCP stream.
* **Data egress: decide before you allow.** Some desk tools send document text to a language model, the one configured in symdesk (a local Ollama or an external provider, as set in symdesk's AI config):
  * `desk_ask` sends the query and the retrieved passages. `notebook_ask` calls `desk_ask`, so it does the same.
  * `desk_transform` sends the text you pass, to the configured provider when one is set.
  * `desk_autofill` (write-class) sends the body of each note it reads, to fill a property.
  * `desk_ingest` and `desk_ingest_reocr` (write-class) send page images to the Ollama vision model when the vision OCR engine is configured (endpoint from symdesk's ingest config, `http://localhost:11434` by default).
  * `desk_search` sends the query text to the embedding model of hybrid retrieval (endpoint from symdesk's retrieval config, `http://localhost:11434/api/embeddings` by default).
  Nothing from the vault reaches a model unless the profile allowlists one of the tools above. The transcript and people-bearing tools (`meeting_get`, `meeting_list`, `notebook_ask`, `desk_ask`) are default-deny like every desk tool, and `desk_related` is hidden without memory.
* **Least privilege.** Allowlist only the tools a profile needs, prefer read-only tools, and add a write-class tool only when the profile must write. Do not give a profile `desk_ask`, `notebook_ask` or the meeting tools unless its harness may see that document content.
* **Migration.** A profile that declared a foreign server named `desk` (`command = "symdesk"`) still loads. The alias now means the bundled worker, so `command`, `args` and `url` are ignored and `symbrain mcp` prints `servers.desk: a foreign server named "desk", which is now the core desk alias …` on stderr. Move the tool names into `tools_allow` (the foreign `access` setting no longer applies), and rename `vault_health` to `desk_vault_health`.

### Building module binaries from Brain sources

The receiving copies under `browse/`, `operate/`, and `scope/` (see their
`SOURCE_PROVENANCE.md` files) are buildable module sources. To run Brain
against binaries built from *these* sources instead of release downloads:

```bash
# Build the enabled modules (or pass --modules browse,operate,scope) from
# this repository and install them into the managed directory.
symbrain setup --from-source /path/to/symaira-brain
```

`DIR` is the directory that contains `browse/`, `operate/` and `scope/`: a
standalone Brain checkout, or the `brain/` subdirectory of the Desktop
repository. Either way it must be inside a Git work tree; the commit recorded
in the provenance sidecar is `git -C DIR rev-parse HEAD`, i.e. the HEAD of the
repository that holds the sources (the Desktop commit when building from
`<desktop>/brain`).

What this does, per module:

- builds the binary from the in-repo module sources (`cargo build` for
  `browse/`, `swift build` for `operate/` and `scope/` — the Swift modules
  are macOS-only and skip cleanly elsewhere),
- installs it atomically into the managed directory (`~/.symaira/bin`),
  which binary resolution prefers over the copy beside `symbrain` and over PATH
  because a `brain-source` provenance sidecar marks it as intentional, and
- writes a `<binary>.provenance.json` sidecar recording `brain-source`
  origin, the exact symaira-brain commit, the module directory, the build
  toolchain and the payload SHA-256.

The runtime then uses these binaries through the normal managed-directory
selection — no second registry, no PATH edits. `symbrain setup --fix` /
`symbrain doctor --fix` treat a brain-source install as intentional state
(never overwritten with a download; the worker cores are no longer downloaded
at all). Replacing it requires an explicit `symbrain setup --from-source`
re-run, or removing the binary and sidecar.

Repairs preserve intentional source builds unless replacement is requested.

Repeatable local replacement packages (archive + SHA-256 + provenance
manifest per module) come from:

```bash
scripts/build-module-packages.sh            # writes dist/modules/
```

**Migration from an existing installation.** `setup --from-source` does not
overwrite Homebrew-managed or historical release binaries; the managed directory
simply takes precedence in Brain's own binary resolution. Direct callers migrate
to the Brain-managed `symbrowse`, `symoperate` and `symscope` binaries (normally
`~/.symaira/bin/…`). Cockpit source aliases for Operate and Scope were removed in
the tune-only cutover. The deprecated historical Homebrew `symbrowse` artifact
remains an explicit migration input only until a signed Brain-side release exists.

**Rollback.** Remove the managed binary and its sidecar
(`rm ~/.symaira/bin/symbrowse{,.provenance.json}` etc.); lookup then falls back
to the copy shipped beside `symbrain`. Profiles need no change in either direction; no browser profiles,
TCC grants, or data are deleted.

**Signature note.** Local source builds are unsigned by definition: their
origin guarantee is the provenance sidecar plus the pinned, verified
receiving sources, not cosign. Release downloads keep pinned-checksum and
cosign publisher verification (where published). Signed, published
Brain-built module artifacts are a separate release gate and are not part
of this local path.

## Command reference

Implemented today:

| Command | Purpose |
|---|---|
| `symbrain init` | Create XDG directories, default `config.toml`, and example profiles |
| `symbrain doctor [--json]` | Check environment, config, state-core binaries, managed runtime cores (symvault, symcockpit), leftover managed copies of `symdesk`/`symbrowse` that are superseded by the shipped ones (`superseded_cores`, with the removal command; nothing is deleted), profiles, harness registrations, cross-core link health (vault reachability/lock state, secret reference resolution, profile-to-harness registration), foreign-server `access = "read"` risk (missing `tools_read`), and recent gateway degradations (state-core crashes/restarts, empty foreign-server exposure; `degradations` in `--json` output) |
| `symbrain setup` | Download and install the pinned separate-product cores (`symvault`, `symcockpit`) to `~/.symaira/bin`; never downloads `symdesk` or `symbrowse` (they ship in the release) and notes leftover managed copies of them |
| `symbrain setup --from-source DIR [--modules browse,operate,scope]` | Build optional module binaries from the in-repo Brain sources at `DIR` and install them into the managed directory with a provenance sidecar (see "Building module binaries from Brain sources" above) |
| `symbrain browse \| operate \| scope <args>` | Run the bundled `symbrowse`, `symoperate` or `symscope` worker with the remaining arguments, inherited stdio and the worker's exit code (`operate` and `scope` are macOS only; exit 1 with a one-line message when the worker is missing) |
| `symbrain profile list \| show \| add \| remove` | Manage profiles under `~/.config/symbrain/profiles/` (`--output table\|json` applies to list/show) |
| `symbrain config path \| get \| set` | Inspect the global configuration path and read or update configuration values |
| `symbrain harness list [--project DIR]` | Inspect every known harness, its global/project config state, and registered MCP servers with transport detail (`--output table\|json`); Hermes is listed read-only from `$HERMES_HOME` (`config.yaml` and every profile config) |
| `symbrain harness health [--harness NAME] [--project DIR]` | Probe the MCP `initialize` handshake of every registered server (stdio servers only; concurrent, bounded per server) |
| `symbrain usage` | AI subscription/token usage per provider |
| `symbrain mcp --profile <name> \| --profile-file <path> [--vault-agent <name>]` | Run the MCP gateway over stdio: merges the vault/memory/skills catalog per the bound profile and routes `tools/call` to the right child. `--profile-file` loads the profile from an explicit TOML file (e.g. a room-local profile) instead of the profiles directory; the two flags are mutually exclusive. `serve` is a deprecated alias for this command (stderr-only notice; see below) |
| `symbrain install --harness <name> --profile <name> [--project DIR] [--dry-run]` | Register symbrain as an MCP server in a harness's config |
| `symbrain uninstall --harness <name> [--project DIR] [--dry-run]` | Remove symbrain's entry from a harness's config (only that entry) |
| `symbrain sync [--project DIR] [--dry-run] [<harness>...]` | Push the canonical instructions/skills source out to installed harnesses (`--output table\|json`, default `table`) |
| `symbrain memory list [--scope <scope>] [--limit <N>]` | List stored memories from the embedded database (`--output table|json`, default table; scope default all, limit default 100, max 1000) |
| `symbrain memory search <query> [--scope <scope>] [--limit <N>]` | Search stored memories by semantic relevance (`--output table|json`, default table; scope default all, limit default 5) |
| `symbrain memory sync --remote <url> [--pull|--push]` | Synchronize memories with a remote memory server (supports encrypted relay; see below) |
| `symbrain memory serve [--port <n>]` | Run the memory HTTP API (the same `/api/sync/*` surface `memory sync --remote` talks to) as a standalone process, bound to `127.0.0.1` (default port 48787; refuses to start when the port is already served on `[::1]` or the wildcard address) |
| `symbrain memory set <content> --kind <kind> [--scope <scope>] [--staged]` | Store a memory in the embedded database through the same write path the MCP gateway uses (`--output table\|json`, default table) |
| `symbrain memory delete <id>` | Remove a memory from the embedded database (`--output table\|json`, default table) |
| `symbrain memory rules [--scope <scope>]` | List the procedural rules stored alongside memories (`--output table\|json`, default table) |
| `symbrain memory query-log [--limit <N>] [--actor <name>]` | Inspect the memory retrieval log — totals, per-tool/per-actor breakdown, recent entries (`--output table\|json`, default table; limit default 50, max 1000) |
| `symbrain skills list` | List the embedded skill library with each skill's install state (`--output table\|json`, default table) |
| `symbrain skills status [--target <target>] [--scope user\|project]` | Classify installed skills and show retained render drift; verified render symlinks use `linked` mode (`--output table\|json`, default table) |
| `symbrain skills targets [--scope user\|project]` | Show the harness targets skills can be installed into, with their skill roots (`--output table\|json`, default table) |
| `symbrain skills log [--skill <name>] [--target <target>] [--limit <N>]` | Read the local skill operation log, newest first (`--output table\|json`, default table) |
| `symbrain skills sync [--dry-run] [--target <target>] [--scope user\|project]` | Repair drifted installs; harness-side edits and conflicts are reported, never overwritten (`--output table\|json`, default table) |
| `symbrain skills doctor [--catalog] [--context-window <tokens>]` | Report the configured skill paths and per-target skill roots (`--output table\|json`, default table). `--catalog` adds a read-only per-target section: skill count and description characters against the listing budget (`--context-window` sets the window, default 200000 tokens), same-named skills across user, project and external roots (managed or unmanaged), and lookalike descriptions (word-set Jaccard >= 0.80) |
| `symbrain skills import \| pull \| install \| uninstall \| render \| validate \| history \| restore` | Manage skill content: import or pull into the library, install, uninstall from every selected target (one result per target, removes the render copy), render per target, validate (`validate --targets` adds advisory per-harness delivery warnings measured on each enabled target's rendered bundle), and read or restore history. `install`, `status` and `sync` warn `source-dirty` when the library skill has uncommitted git changes; `install --require-clean` refuses such a source |
| `symbrain activity search <query> --from <RFC3339> --to <RFC3339> --limit <N> --max-tokens <N>` | Search bounded, redacted activity summaries (explicit time and result/token bounds required) |
| `symbrain activity get <id> --max-tokens <N>` | Read one bounded, redacted activity item with provenance |
| `symbrain activity status --max-tokens <N>` | Show bounded activity-store status without content |
| `symbrain audit tail [-n N] [--profile <name>] [--json]` | Inspect the local JSONL audit log — last `N` entries (default 20), optionally filtered by profile. `--json` emits a JSON array of entries |
| `symbrain vault` | Passthrough to symvault |
| `symbrain guard` | Absorbed symguard commands (decide, scan, doctor, grants, version) |
| `symbrain version` | Print version, Rust toolchain, and OS/arch (`--output table|json`, default `table`) |
| `symbrain help` | Show this help message |


> The stdio gateway previously lived at `symbrain serve`; it moved to
> `symbrain mcp` (per the CLI vocabulary, `<tool> mcp` starts the stdio MCP
> server). `serve` remains as a deprecated alias for one minor release and
> prints its notice to **stderr only**, keeping stdout a clean JSON-RPC
> transport. Harness configs written by `install`/`sync` use `mcp`.
> Re-run `symbrain install` (or `symbrain sync`) after upgrading to refresh
> pre-existing harness entries.

### Harness inventory schema

`symbrain harness list --output json` emits schema version `2`. Each
server is an object carrying transport detail — how to reach it, not just
its name — so downstream consumers (e.g. symcockpit's MCP health view)
can connect without re-parsing harness configs:

```json
{
  "schema_version": 2,
  "project_dir": "/path/to/project",
  "harnesses": [
    {
      "name": "claude",
      "display_name": "Claude Code",
      "global": {
        "path": "~/.claude.json",
        "exists": true,
        "parsed": true,
        "servers": [
          {
            "name": "symbrain",
            "transport": "stdio",
            "command": "symbrain",
            "args": ["mcp", "--profile", "personal"]
          }
        ]
      },
      "project": {
        "path": "/path/to/project/.mcp.json",
        "exists": false,
        "parsed": false,
        "servers": []
      }
    }
  ]
}
```

Per server, `transport` is taken verbatim from an explicit `transport`
field, else from `type`, so custom values such as `sse` are preserved as
written; without either field it is inferred from the entry shape (`url` →
`http`, otherwise `stdio`). `command` and `args` describe the stdio
invocation, and `url` the HTTP endpoint.
`env_names` lists the environment variable *names* an entry reads — **values
are never emitted**, so a config carrying a plaintext key cannot leak it
through the inventory.

`global` always describes the user-level config. `project` is included only
for harnesses with a project-local config and when `--project DIR` was given.
Missing files are reported with `exists: false`; malformed files keep
`exists: true`, set `parsed: false`, and include an `error` without aborting
the inventory. Consumers should treat `schema_version` as the compatibility
boundary and silently fall back to their built-in harness list when `symbrain`
is absent or returns an unsupported schema.

**Migration from schema 1.** Schema 1 reported `servers` as a list of bare
name strings; schema 2 replaces each entry with an object. Consumers that
only need names can read `.servers[].name`. A config entry with no command,
args, or url (e.g. a bare name placeholder) still appears with only `name`
and `transport` populated.

`install`/`uninstall` write a working MCP entry that *points at*
`symbrain mcp --profile <name>` — the harness spawns the gateway
automatically when it connects. Alongside the policy-filtered child
tools, the gateway registers two tools of its own that are never
filtered:

- **`bootstrap`** — call this first in every session. It returns the
  active profile's exposure summary (which cores and tool sets are
  available) and the live tool catalog, names only — vault values are
  never included.
- **`patterns`** — list promoted patterns: recurring tool-call sequences
  (episode names only, never arguments or values) that have recurred
  across sessions for this profile. Read-only context — symbrain never
  executes a pattern; artifacts that stabilize into durable authored
  content belong to symskills.
- **`get_ai_usage`** — profile-gated via `[servers.usage] enabled`. Fetches
  AI subscription/token usage across the ported providers (Claude, Codex,
  Copilot, Cursor, Kimi, Moonshot, Nous Portal, OpenCode, OpenRouter,
  Antigravity) and returns the same schema-versioned report as
  `symbrain usage --output json`. Read-only; unconfigured providers are
  reported as not set up, never as errors. Credential environment variables
  accept `symvault://<path>.<field>` references, for example
  `symvault://kimi-code/api-key.api_key` (`vault://` remains a deprecated
  alias). A path without a field is rejected with a hint instead of sending
  the whole entry listing as the credential.
  A reference that cannot be resolved is reported as `configured: true` with
  a credential-resolution error, not as an absent credential; no provider
  request is started for that failure.

### Migration from `recipes`

The gateway-owned MCP tool was renamed from `recipes` to `patterns` in the
v0.8 line. Update clients that call the old tool name and rename the global
configuration section from `[recipes]` to `[patterns]`. Episode history stays
in the legacy `~/.local/share/symbrain/recipes/` directory and is read by the
new implementation without migration.

## Security notes

symbrain's job is **least exposure**, not call-time hardening — see the
boundary table above. The vulnerability-report scope for each shipped module
(gateway, Browse, Operate) is in [.github/SECURITY.md](../.github/SECURITY.md#scope).
Concretely:

- **What it protects against:** an over-broad harness connection seeing or
  using tools it has no business touching. A `restricted` profile's vault
  mode never exposes a tool that returns raw secret material — the harness
  literally cannot call `get_entry`, because that tool is absent from its
  `tools/list`, not merely discouraged.
- **What it does not protect against:** a malicious or compromised harness
  process abusing the tools its profile *does* expose (e.g. a `personal`
  profile with `vault` in `full` mode). There is no per-call approval, no
  risk scoring, and no human-in-the-loop confirmation in symbrain itself —
  that is the guard module's job (`symbrain guard`).
- **Audit log:** when enabled (default: on), every routed tool call is
  recorded as JSONL under `~/.local/share/symbrain/audit/<profile>.jsonl`
  with who/what/when. Vault call arguments and results are never written to
  the audit log or to any error string, regardless of the `verbose` audit
  setting — `verbose` only adds non-vault tool arguments to the record,
  but content-bearing fields (e.g. memory `content`) are always redacted
  and values are capped at 256 characters.
- **Config files on disk:** profiles and the global config are written with
  `0o600` permissions; XDG directories are created `0o700`. Harness config
  files are backed up before symbrain edits them (`symbrain install` /
  `uninstall`).
- **Standalone by design:** symbrain never compiles against sibling repos.
  Child state-core binaries are located at runtime via `PATH` lookup with a
  timeout; a missing one is a `doctor` warning, never a hard failure.

Found a security issue? Please report it privately rather than opening a
public issue — see [SECURITY.md](../.github/SECURITY.md) for how to report it.

## XDG paths

| Purpose | Path | Overridable via |
|---|---|---|
| Config (`config.toml`, profiles) | `~/.config/symbrain/` | — |
| Instructions (global source) | `~/.config/symbrain/instructions.md` | `$XDG_CONFIG_HOME` (absolute values) |
| Data (audit log) | `~/.local/share/symbrain/` | `$XDG_DATA_HOME` |
| Cache | `~/.cache/symbrain/` | `$XDG_CACHE_HOME` |

Config resolution for `config.toml` intentionally does not consult
`$XDG_CONFIG_HOME` (it reuses `corekit/configkit`'s fixed path resolution),
so a profile written by `symbrain init` is always the exact file later
commands read back. The canonical global instruction source does consult an
absolute `$XDG_CONFIG_HOME`, falling back to `~/.config`; project-local
instructions remain at `<project>/.symbrain/instructions.md`.

## Supported platforms

Product scope is Apple (macOS on Apple Silicon and iOS) plus Web. Linux remains
supported for CI/server use and the existing CLI distribution.

| Surface | Supported targets |
|---|---|
| CLI release archives | macOS arm64, Linux amd64 and arm64 |
| Native apps | macOS Apple Silicon and iOS |
| Web | Browser-based clients |

Native Windows and macOS Intel are unsupported. New releases do not include
Windows or darwin-amd64 archives or Scoop manifests. Existing platform-specific
source and historical release evidence remain for a separate cleanup; they do
not imply native acceptance or support. Linux and macOS arm64 parity, security
and port-contract gates remain unchanged. See [#990](https://github.com/danieljustus/symaira-brain/issues/990).

## Building

Download the archive for your platform from the [latest GitHub
Release](https://github.com/danieljustus/symaira-brain/releases/latest),
extract it, and place `symbrain` on your `PATH`.

Or build from source:

```bash
git clone https://github.com/danieljustus/symaira-brain.git
cd symaira-brain
cargo build --release --locked -p symbrain-cli
./target/release/symbrain version
```

Requirements: the Rust toolchain pinned in `rust-toolchain.toml` (rustup
installs it automatically). No Go toolchain is needed for anything in this
repository.

### Development

```bash
make build        # release symbrain binary
make test         # cargo test -p <every Brain crate> (joined root workspace)
make lint         # rustfmt check + clippy -D warnings
make fmt          # cargo fmt -p <every Brain crate>
make rust-check   # complete gate: fmt, check, clippy, tests, doc tests,
                  # cargo-audit, cargo-deny and the sealed oracle fixtures
make parity-smoke # replay the frozen Go CLI transcripts against the Rust binary
```

`make rust-check` needs the pinned audit tools:

```bash
cargo install cargo-audit --version 0.22.2 --locked
cargo install cargo-deny --version 0.20.2 --locked
```

The Go implementation was removed after the Rust cutover. Its observable
behavior stays pinned: every Go-recorded oracle output is a committed,
sha256-sealed fixture with provenance (`scripts/oracle-freeze`,
`migration/evidence/oracle-freeze-781`), replayed by the Rust tests and by
`make parity-smoke` / `make init-differential`. The gate fails on a missing,
changed or unregistered fixture and never skips. The contract-by-contract
history is in the [contract matrix](migration/contract-matrix.csv) and
[MIGRATION-RUST.md](MIGRATION-RUST.md).

The root Rust workspace enforces an 80% line-coverage floor. Run
`make coverage` (or `make rust-coverage` without the badge files) with the
pinned `cargo-llvm-cov 0.6.21` and LLVM tools; see [the coverage policy and
measured scope](scripts/rust-coverage/README.md).

See [AGENTS.md](AGENTS.md) for coding conventions, package layout, and the
full architectural boundary rules referenced above. See
[CONTRIBUTING.md](../CONTRIBUTING.md#working-on-brain-brain) for the PR process, and
[CODE_OF_CONDUCT.md](.github/CODE_OF_CONDUCT.md) for community
expectations.

## Native Apps

Native SwiftUI apps for macOS and iOS are included in the repo. They use
[`symaira-corekit`](https://github.com/danieljustus/symaira-corekit) (AppKit modules) for
theme, CLI runner, and tool detection.

![SymBrain macOS dashboard](assets/dashboard.png)

*Historical application screenshot, retained as documentation. It predates the Liquid Topography rollout and has not been restyled to imply a newer running build.*

### Build from source

```bash
brew install xcodegen   # if not already installed
./scripts/set-app-version.sh
xcodegen generate
xcodebuild build -project SymBrain.xcodeproj -scheme SymBrain -destination 'platform=macOS'
```

### Open in Xcode

```bash
./scripts/set-app-version.sh
xcodegen generate
open SymBrain.xcodeproj
```

**Symaira Brain** (macOS) uses the shared Symaira workspace with seven
destinations: **Overview** (doctor health, the optional Operate and Scope
modules, recent activity), **Harnesses** (install, change profile, dry-run
sync), **Profiles**, **Memory** (memories, rules, query log, health),
**Skills** (library, installs and sync, operation log, health),
**Credentials** (vault unlock, masked secrets with TOTP, approval requests,
file import) and **Activity** (every routed tool call, filterable by server
and profile). Settings (⌘,) holds appearance, the CLI path and updates; ⌘1 to
⌘7 switch destinations, ⌘R refreshes and ⌘N runs the page's primary action.
**SymBrainMobile** (iOS) is a read-only companion showing the state-core
overview, tool registry, and setup guide.

### iOS TestFlight

The companion ships to internal TestFlight testers only (external testing
and the App Review 4.2 assessment come later). `scripts/ios-testflight.sh`
builds an unsigned check (`preflight`), a signed archive (`archive`), an App
Store IPA (`export`) or uploads it (`upload`), with Xcode automatic signing
through the App Store Connect API key. Build numbers are UTC timestamps, so
local and CI uploads stay monotonic.

```bash
scripts/ios-testflight.sh preflight
symvault run --env ASC_API_KEY=apple-developer/notary-api-key.password \
  --env ASC_KEY_ID=apple-developer/notary-api-key-id.password \
  --env ASC_ISSUER_ID=apple-developer/notary-api-issuer-id.password -- \
  scripts/ios-testflight.sh upload
```

`symvault run` starts the script with a clean environment, so pass
`IOS_BUILD_ROOT` or `BUILD_NUMBER` after `--` (for example
`-- env IOS_BUILD_ROOT=/path scripts/ios-testflight.sh upload`). The manual
**iOS TestFlight** workflow runs the same script with the `release`
environment's key.

## License

Apache License 2.0 — see [LICENSE](LICENSE).
