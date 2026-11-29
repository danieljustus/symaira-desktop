# Rust release pipeline

The unified release of `danieljustus/symaira` publishes Brain together
with Desktop: `.github/workflows/release.yml` (repository root; the file name is
part of the cosign identity) runs on every `v*` tag. These scripts live in
`brain/scripts/rust-release/` and are called from the repository root.

| Job | Output |
|---|---|
| `preflight` | Tag is SemVer, `scripts/release/set_version.py --check` (every version site reads the tag), unit tests of the release tooling. |
| `brain-checks` | `make rust-check` in `brain/` on the tagged commit. |
| `build-brain` (three native runners) | `symbrain_<version>_<os>_<arch>.tar.gz` (built from `brain/`) and `symbrowse_<version>_<os>_<arch>.tar.gz` (built from `brain/browse/`, its own workspace and toolchain, `--locked --release`) for macOS arm64 and Linux amd64/arm64. The `symbrain` archive is the release bundle: besides `symbrain` it holds the built-in workers `symbrowse` (all platforms) and, on macOS, `symoperate` and `symscope` (SwiftPM, release configuration), each a top-level executable. The standalone `symbrowse` archive is unchanged and holds only its own binary. Every archive also has `AGENTS.md`, `LICENSE` and `README.md` (no Go fallback) and is smoke-tested on its own platform. |
| `build-cli` | The three `symaira_<version>_<os>_<arch>.tar.gz` archives (`scripts/release/build.sh`). |
| `release` | The only job that creates the GitHub release. Developer ID signed and notarized darwin Brain binaries (`com.symaira.brain.cli`, `com.symaira.browse.cli`, `com.symaira.operate.cli`, `com.symaira.scope.cli`), one combined `checksums.txt` (all nine archives), the archive contract checks of both halves plus `package.py verify-set`, one CycloneDX SBOM per Brain archive, a keyless cosign signature and certificate for every asset, the release (read back and re-verified) and **only** `Formula/symaira.rb` in `danieljustus/homebrew-tap` (the `symbrain`/`symbrowse` formulae there are retired `disable!` stubs owned by the tap). |
| `release-macos-app`, `bump-homebrew-cask` | Desktop app DMG/zip (added to the existing release) and the `symaira-app` cask. The Brain app DMG and the `symbrain` cask are retired. The old `symdesk-app` cask needs a manual `brew uninstall --cask symdesk-app && brew install --cask danieljustus/tap/symaira-app` (see `docs/RELEASE-NOTES-v0.17.0-draft.md`). |

Linux builds run on Ubuntu 22.04, so they need glibc 2.35 or newer. Apple
cannot staple a notarization ticket to a bare command-line binary: Gatekeeper
checks it online instead.

`.github/workflows/release-candidate.yml` builds the same nine archives as an
unpublished, unsigned candidate on manual dispatch and on pull requests that
change the release tooling. It never creates a tag, release or tap update.

```sh
gh workflow run release-candidate.yml --ref main   # unpublished candidate
```

## Tools

| Script | Purpose |
|---|---|
| `package.py archive` | Reproducible archive for one product (`--product symbrain`, the default, or `symbrowse`) and platform (same inputs + `SOURCE_DATE_EPOCH` → same bytes). `--extra-binary NAME=PATH` (repeatable, symbrain only) bundles a worker at the top level of the archive. |
| `package.py checksums` | `checksums.txt` in `sha256sum` format over every `.tar.gz` of the directory (the unified release uses `scripts/release/package.py checksums`, which writes the combined file). |
| `package.py verify` | Release contract: exactly the six Brain archives (both products on all three platforms; `--foreign-prefix symaira_` lets the nine-archive release directory pass: those archives are only checked against `checksums.txt`), exact members and modes (the symbrain archive including its bundled workers per platform), documentation identical to the tree, matching checksums. |
| `smoke.py` | Native smoke test of one archive (`--product`): no Go fallback, `version`, `help` and native flag validation; for the symbrain archive also `version` of every bundled worker. |
| `manifests.py` | Historical renderer for `Formula/symbrain.rb` and a disabled `symbrowse.rb` stub. No release workflow calls it (`release.yml` and `release-candidate.yml` both render only `Formula/symaira.rb`): the tap owns retired `disable!` stubs and must not have them overwritten. Kept for historical readback/tests; do not use it for a new release. |

## Verifying a release

```sh
identity=https://github.com/danieljustus/symaira/.github/workflows/release.yml@refs/tags/v<version>
cosign verify-blob --certificate checksums.txt.pem --signature checksums.txt.sig \
  --certificate-identity "$identity" \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com checksums.txt
shasum -a 256 -c checksums.txt
python3 brain/scripts/rust-release/package.py verify --version <version> --dir <dir with archives and checksums.txt> --foreign-prefix symaira_
codesign --verify --strict --check-notarization -R '=anchor apple generic and certificate leaf[subject.OU] = "M4744F3TAA" and identifier "com.symaira.brain.cli"' symbrain
codesign --verify --strict --check-notarization -R '=anchor apple generic and certificate leaf[subject.OU] = "M4744F3TAA" and identifier "com.symaira.browse.cli"' symbrowse
```

`symbrowse` archives are verified the same way (cosign `.sig`/`.pem` next to
every archive and SBOM, `checksums.txt`).

The identity in the example above matches v0.17.0 and later. To verify a
pre-rename v0.16.x artifact, use the old repository path in the identity:
`https://github.com/danieljustus/symaira-desktop/.github/workflows/release.yml@refs/tags/v<version>`.
Rolling back means installing the previous Rust release; after a release, the pinned `symbrowse` entry in
`brain/rust/symbrain-managed/assets/manifest.json` is repinned from the published
checksums.

There is no rollback to the Go releases (v0.12.x and earlier): their assets
stay on their GitHub releases as history, but the tap is never pointed back at
them.
