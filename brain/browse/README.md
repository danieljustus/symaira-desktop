# Symaira Brain Browse module

> **Current ownership — source/consumer cutover completed 2026-09-13:** Browse remains actively developed as the optional Brain module in this directory. Its source owns isolated sessions/workers and direct non-agent access such as Desktop web clipping. The former `symaira-browse` repository is archived; no signed Brain-built module release or package-manager replacement has shipped.

> The browser an agent can operate while a person can take over at any time — without losing the session.

**Status:** Brain-owned source and managed local consumption are verified. Install from a verified Brain checkout; historical Browse releases and the deprecated `symbrowse` formula are migration inputs only.

## Local managed install

```bash
symbrain setup --from-source /absolute/path/to/symaira-brain --modules browse --json
~/.symaira/bin/symbrowse version
```

The managed binary receives a provenance sidecar. The nested Rust workspace remains independently buildable for development with `cargo build --release --locked -p symbrowse-cli` from this directory. The command reference below describes the direct `symbrowse` interface; it does not imply a new published release channel.

## Why symbrowse

- **Agent-operable Chrome sessions** — a real Chrome instance driven over the DevTools Protocol, with durable sessions instead of one-shot page fetches. If JavaScript, redirects, cookies, or interaction are needed, this is the tool.
- **Plain-HTTP fetch through MCP** — the absorbed `symfetch` static engine exposes `fetch_url`, `fetch_batch` and `wayback_snapshots` as MCP-only Tier 0 tools. There is no CLI `fetch` command; CLI users can use `read` with a daemon started as `--engine static`, while `batch` remains a generic command batcher.
- **Stable element references** — deterministic `@ref`s across navigation and re-renders, so an agent's plan doesn't break when the DOM reflows.
- **Out-of-band handoff** — hand control to a human for 2FA, CAPTCHA, or approval mid-session, then resume agent control without losing state.
- **Direct-consumer friendly** — `symbrowse` remains a direct CLI/MCP worker interface and does not require Brain memory, a gateway or an agent profile; Brain only owns its source and managed-install path.

## Development build

The supported user-facing installation is the managed Brain route above. For source development in this nested Cargo workspace (toolchain pinned in `rust-toolchain.toml`):

```sh
cargo build --release --locked -p symbrowse-cli
./target/release/symbrowse version
```

Do not add a `cargo install` or Homebrew recipe for this Brain-owned source tree before the separate signed-release and package-manager migration gate is approved.

## Quick start

```sh
./symbrowse open "https://example.com" --session research
./symbrowse snapshot --session research
./symbrowse read --engine-hint --session research
```

`open` loads the page in a real Chrome, `snapshot` renders the interactive
tree with stable `@ref`s, and `read` returns the page as markdown in the
SymFetch output schema. `read` is browser-backed with the default daemon
engine. For a browserless CLI read, start the session daemon explicitly with
the JS-free static engine:
`./symbrowse daemon --session <name> --engine static`.

`batch` is a generic command batcher; it is not the `fetch_batch` URL-fetch
capability. The latter is available through the MCP Tier 0 tool only.

### Example session

```text
$ ./symbrowse open "https://example.com" --session research
open https://example.com/ (HTTP 200)

$ ./symbrowse snapshot --session research
snap-1 tree:
- document "Example Domain" [ref=e5]
  - heading "Example Domain" [ref=e2]
  - paragraph [ref=e1]
    - statictext "This domain is for use in documentation examples without needing permission. Avoid use in operations." [ref=e12]
  - paragraph [ref=e10]
    - link "Learn more" [ref=e6]
      - statictext "Learn more" [ref=e5]

$ ./symbrowse read "https://example.com" --session research --engine-hint
---
title: Example Domain
url: https://example.com
fetched_at: "2026-08-27T09:28:27Z"
lang: en
tokens_est: 139
---

# Example Domain

This domain is for use in documentation examples without needing permission.

[Learn more](https://iana.org/domains/example)
```

The `snapshot` output above is abbreviated; the real output carries stable
`@ref` keys for every node so later commands can address elements across
navigation and re-renders.

## Usage

`symbrowse` has two modes in one binary:

- **Static fetch** — the MCP-only Tier 0 tools `fetch_url` / `fetch_batch` /
  `wayback_snapshots` use the absorbed `symfetch` pipeline. On the CLI, use
  `read` for a page; it is browser-backed by default and browserless only when
  the daemon was started with `--engine static`. `batch` only batches commands.
- **Interactive agent browser** — `open`, `snapshot`, `click`, `fill`,
  `type`, `press`, `wait`, `find`, `get`, `back`/`forward`/`reload` drive a
  real Chrome session with stable refs, cookies/storage state,
  out-of-band handoff, journal, flows, and network control.

```text
$ ./symbrowse version
symbrowse v0.8.0

$ ./symbrowse --help
symbrowse is the standalone command-line entrypoint for Symaira Browse.

Usage:
  symbrowse [command]

Core Commands:
  batch          Run multiple commands in one process and report per-item status
  check          Check a checkbox or radio element
  click          Click an element matching a selector or @ref
  dblclick       Double-click an element matching a selector or @ref
  fill           Fill an input element, replacing its content
  find           Find an element semantically and optionally act on it
  focus          Focus an element matching a selector or @ref
  get            Inspect page and element values
  goto           Navigate to a URL (alias for open)
  hover          Hover over an element matching a selector or @ref
  is             Check page and element state
  open           Open a URL in the browser and wait for load
  press          Press a keyboard key on an element
  read           Render the page as markdown (or JSON) in the symfetch output schema
  screenshot     Capture the page (viewport, --full page, or --selector element)
  scroll         Scroll the page or an element by pixel amount
  scrollintoview Scroll an element into the visible viewport
  select         Select an option from a drop-down element
  snapshot       Render the accessibility tree
  type           Type text into an element, appending to its content
  uncheck        Uncheck a checkbox element
  wait           Wait for a browser condition

Navigation Commands:
  back           Navigate back in page history
  dialog         Handle JavaScript dialogs (accept, dismiss, status, auto)
  forward        Navigate forward in page history
  frame          Address nested frames (tree, select, main)
  reload         Reload the current page
  tab            Manage session tabs (list, new, switch, close)

State Commands:
  auth           Credential management through symvault (no plaintext)
  cookies        Inspect and manage cookies of the current page origin
  handoff        Hand the session over to the human without losing it (2FA, CAPTCHA, approval)
  journal        Inspect the append-only action journal
  oob            Inspect the out-of-band human channel
  profiles       List discovered Chrome profiles available for reuse
  session        Inspect browser sessions
  set            Apply session-wide emulation settings (viewport, device, geo, offline, headers, media, user-agent)
  state          Save, restore and manage named browser session states
  storage        Inspect and manage per-origin web storage
  watch          Watch an agent session: stream the action journal live (read-only)

Network Commands:
  downloads      Show download events (origin URL, size, checksum) or set the download directory
  network        Inspect, mock and export page network activity (issue #59)
  upload         Upload files into a file input (path-guarded, issue #63)

Debug Commands:
  a11y           Run an axe-core accessibility audit on the current page
  cache          Inspect the truncate-and-store output cache
  config         Inspect symbrowse configuration
  console        Show or clear the page console buffer
  daemon         Run or inspect the symbrowse daemon
  diff           Compare snapshots, screenshots and URLs
  doctor         Check browser discovery and local runtime prerequisites
  errors         Show or clear uncaught page errors
  eval           Execute JavaScript in the active page (issue #60)
  mcp            Start the MCP stdio server (JSON-RPC 2.0 over stdin/stdout)
  policy         Inspect the local risk policy
  trace          Export and replay repeatable action traces
  upgrade        Check for and apply symbrowse updates
  version        Print the symbrowse version

Flows Commands:
  flow           Validate, run and record declarative browser flows

Additional Commands:
  completion     Generate the autocompletion script for the specified shell
  help           Help about any command

Flags:
  -h, --help            help for symbrowse
      --json            print the unified machine-readable output envelope (shorthand for --output json)
      --output string   output format: text, json or yaml (--json is shorthand for --output json) (default "text")
  -v, --version         version for symbrowse

Use "symbrowse [command] --help" for more information about a command.
```

## MCP / Agent integration

`symbrowse mcp` runs a JSON-RPC-2.0 MCP server over stdio. Tools proxy to the
local daemon; every session is isolated; the domain allowlist and the SSRF
guard apply in MCP mode. The three SymFetch contracts are exposed as
first-class Tier 0 tools, so clients can switch from the retired `symfetch`
runtime without losing fast fetch, batch fetch, or Wayback discovery. Start
with `fetch_url` for a static page, use `fetch_batch` for independent URLs, and
use `wayback_snapshots` for archive discovery. If a fetch response carries an
`escalate` hint or the page needs JavaScript, browser state, or interaction,
continue with `read` or the interactive `open`/`snapshot` flow.

```sh
symbrowse mcp                 # default profile (core), SSRF guard on
symbrowse mcp --tools all     # full tool surface
symbrowse mcp --allow-private # allow private/loopback targets explicitly
```

See [docs/mcp.md](docs/mcp.md) for setup, tool profiles, the SymFetch
migration, and the Hermes config switch.

## Configuration

Configuration follows XDG conventions with a `SYMBROWSE_` environment prefix
and a `config.toml` (via `configkit`). Key settings: domain allowlist,
SSRF guard, cache TTL and directory, state retention, autosave policy, and
Chrome executable override. See the complete [configuration and environment
reference](docs/config.md), [docs/state.md](docs/state.md) for state encryption,
and [docs/allowlist.md](docs/allowlist.md) for the network policy.

### Transport modes

The Rust build selects exactly one transport per session: `mode = "static"`
(JS-free HTTP, no browser identity) or `mode = "browser"` with an explicit
engine (`chrome`, `safari` or `firefox`). The former `compat` mode (the
Go/AzureTLS sidecar) is **retired**: selecting it through `mode` in
`config.toml`, `SYMBROWSE_MODE` or `--mode` fails with the typed
`transport_retired` error (`config` error code, exit status 9) and never falls
back to `static` or `browser`. Remove `mode = "compat"` or switch to `static`
or `browser`. Details: [browser transport
contract](docs/rust-port/browser-transport-contract.md).

## Documentation

- [docs/tiers.md](docs/tiers.md) — escalation tiers and `read --engine-hint`
- [docs/mcp.md](docs/mcp.md) — MCP server setup, tool profiles, SymFetch migration
- [docs/errors.md](docs/errors.md) — stable error schema
- [docs/output-schema.md](docs/output-schema.md) — read/output schema
- [docs/benchmarks.md](docs/benchmarks.md) — benchmark results
- [docs/ssrf.md](docs/ssrf.md) — SSRF guard (private/loopback targets; MCP default deny, `--allow-private`)
- [docs/injection.md](docs/injection.md) — prompt-injection scan
- [docs/allowlist.md](docs/allowlist.md) — domain allowlist network policy
- [docs/config.md](docs/config.md) — configuration files, environment variables and precedence
- [docs/notarize.md](docs/notarize.md) — macOS notarization and API-key secret mapping
- [docs/state.md](docs/state.md) — state encryption and retention

## Ecosystem

Symaira Browse is part of the [Symaira](https://symaira.com) product family:
it is the browser/agent-navigation core, complementing the Markdown-vault
workspace (`symdesk`), the credential vault (`symvault`), and the FRITZ!Box
controller (`symfritz`). It talks to the shared `corekit` render pipeline
(`domkit`) and follows the same CGO-free, zero-stdio-pollution conventions
as its siblings.

## Development

See [CONTRIBUTING.md](CONTRIBUTING.md) for the full contribution workflow.
Run these checks from the `browse/` workspace directory. Browse has no
workspace-local Makefile. Real-Chrome end-to-end tests stay opt-in behind
`SYMBROWSE_E2E=1`, so the default test run touches no live browser:

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
cargo test --workspace --locked
```

See the [CI workflow](../../.github/workflows/brain-ci.yml) for Browse's CLI/MCP smoke
checks and the native browse workflows.

Changes to the default branch are squash-merged only.

## Contributing · Security · License

- [CONTRIBUTING.md](CONTRIBUTING.md) — contribution workflow
- [SECURITY.md](../../.github/SECURITY.md) — security reporting policy
- [AGENTS.md](../AGENTS.md) — repository rules for contributors and agents

Licensed under the Apache-2.0 license. See [LICENSE](../LICENSE).
