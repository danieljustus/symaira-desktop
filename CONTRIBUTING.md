# Contributing to SymDesk

Thanks for helping improve SymDesk. Contributions should preserve the project’s local-first, standalone-first design and keep the Markdown vault contract stable.

## Before opening a pull request

- Explain the user-visible problem and the smallest useful change.
- Keep public and Pro boundaries intact; do not add cloud, billing, or tenant-management code to this repository.
- Preserve zero stdout pollution for the MCP server and the frozen Go-recorded contracts.
- Update tests and documentation when behavior or contracts change.

## Local checks

The core is Rust (toolchain pinned in `rust-toolchain.toml`); no Go toolchain is needed. The Go implementation was retired in RUST-019: its last commit is `36aad3d4` (tag `v0.12.2`), where the Go sources stay readable in git history.

```sh
make build
make lint
make test
make port-contract # fixture checksums + frozen replay of the Go-recorded fixtures
```

Never edit committed fixtures under `testdata/port/` by hand or regenerate them: the Go generators are gone, so `scripts/rust-port/provenance_check.py` pins every fixture byte.

For macOS app changes, also run:

```sh
xcodegen generate
xcodebuild build -project SymDesk.xcodeproj -scheme SymDesk -destination 'platform=macOS'
xcodebuild test -project SymDesk.xcodeproj -scheme SymDeskCoreTests -destination 'platform=macOS'
```

## Pull requests

Use a focused branch and describe the change, verification performed, and any compatibility or migration notes. Keep commits small enough to review. Pull requests should be ready for CI and should not include credentials, generated build output, local vault data, or audit artifacts.

## Working on Brain (`brain/`)

Symaira Brain (`symbrain`, merged from the former `symaira-brain` repository)
lives in `brain/`. Its Rust crates (`brain/rust/*`) are members of the repository's root Cargo
workspace (one `Cargo.toml`, one `Cargo.lock`, one target directory with Desktop; see
[docs/one-core/p6-workspace-join.md](docs/one-core/p6-workspace-join.md)). `brain/browse`
and `brain/fuzz` keep their own workspaces. Run its targets with `make -C brain <target>`;
they select the Brain packages with `-p` and never build Desktop. The conventions, crate layout
and boundary rules are in [brain/AGENTS.md](brain/AGENTS.md); this file only
covers setup and process.

- [rustup](https://rustup.rs); the toolchain pinned in the root `rust-toolchain.toml`
  is installed automatically.
- For `make -C brain rust-check`: `cargo install cargo-audit --version 0.22.2 --locked`
  and `cargo install cargo-deny --version 0.20.2 --locked`.

```sh
make -C brain build       # release symbrain binary
make -C brain test        # cargo test -p <every Brain crate>
make -C brain lint        # rustfmt check + clippy -D warnings
make -C brain fmt         # cargo fmt -p <every Brain crate>
make -C brain fmt-check   # fail if rustfmt would change any file
make -C brain rust-check  # complete gate, as in CI
make -C brain parity-smoke init-differential   # frozen Go-transcript replays
```

Brain's CI is `.github/workflows/brain-ci.yml` (plus the `brain-browse-*.yml`
workflows). Its jobs start on every pull request and skip themselves when the
change set does not touch `brain/` (`brain/scripts/ci-changed-areas.sh`).
Keep commits focused, reference the issue a PR addresses (e.g. `Closes #123`),
and make sure `make -C brain test` and `make -C brain lint` pass before
requesting review.

## Reporting security issues

Do not open a public issue for a suspected vulnerability. Follow [SECURITY.md](.github/SECURITY.md) instead.
