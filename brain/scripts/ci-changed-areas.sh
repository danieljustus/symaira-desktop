#!/usr/bin/env bash
#
# Maps changed paths (one per line on stdin, repository-relative to the git top
# level) to the jobs they can affect in .github/workflows/brain-ci.yml and
# prints `native=true|false`, `gui=true|false` and `brain=true|false` for
# $GITHUB_OUTPUT.
#
#   brain:  every Brain job that is not macOS-only (build-test, stdio-hygiene,
#           rust-audit, coverage, ...); anything under brain/ or a Brain
#           workflow in the repository root
#   native: build-test-macos, rust-mcp-fuzz-smoke
#   gui:    gui (Xcode build of the Swift app and SymBrainCore tests)
#
# Brain lives in brain/ of the Desktop repository. A path outside brain/ and
# outside the Brain workflows (.github/workflows/brain-*.yml) belongs to
# Desktop or to the shared repository files and sets nothing, so a Desktop-only
# change skips every Brain job (a skipped job still reports its check). A Brain
# workflow change runs everything. The one exception is the root Cargo workspace
# files (Cargo.toml, Cargo.lock, rust-toolchain.toml, deny.toml, .cargo/): Brain's
# crates are members of that workspace, so they run the native Brain jobs.
#
# Fail-closed by design: a path under brain/ this table does not list as inert
# or native-only sets all flags, and an empty change set sets all of them. Only
# paths listed as inert may skip a job. An inert path whose file name or path
# (relative to brain/) is referenced by a tracked non-documentation file under
# brain/ counts as code, because tests and generators read some documents. Add
# new source areas here when you add them, and extend test-ci-changed-areas.sh
# with a case for each.
set -euo pipefail

# The Brain root; the test points it at a throwaway repository.
brain_dir=${CI_AREAS_BRAIN_DIR:-"$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"}

native=false
gui=false
brain=false
seen=false

# Documentation and metadata nothing builds or reads, unless referenced.
# $1 is relative to brain/.
referenced() {
  local path=$1 name
  name=${path##*/}
  git -C "$brain_dir" grep -q -F -e "$path" -e "$name" -- . \
    ':(exclude)*.md' ':(exclude)docs/**' \
    ':(exclude)scripts/ci-changed-areas.sh' ':(exclude)scripts/test-ci-changed-areas.sh' \
    2>/dev/null
}

while IFS= read -r path || [ -n "$path" ]; do
  [ -n "$path" ] || continue
  seen=true
  case "$path" in
    # The Brain CI wiring in the repository root runs all jobs.
    .github/workflows/brain-*.yml)
      brain=true; native=true; gui=true
      continue ;;
    # A5a-2: SymBrainCore and its tests moved into the Desktop root. Changes to
    # those sources, the Desktop app sources (which host the Credentials page)
    # or the XcodeGen manifest must run the Core gui job again.
    Sources/SymBrainCore/* | Tests/SymBrainCoreTests/* | Sources/SymDeskApp/* | project.yml)
      gui=true
      continue ;;
    # The root Cargo workspace holds Brain's crates next to Desktop's (plan P6):
    # its manifest, lock, toolchain pin and dependency policy decide what Brain
    # builds and gates, so they run the native Brain jobs (not the Xcode job).
    Cargo.toml | Cargo.lock | rust-toolchain.toml | deny.toml | .cargo/*)
      brain=true; native=true
      continue ;;
    brain/*) ;;
    # Desktop and shared repository files: no Brain job.
    *) continue ;;
  esac
  brain=true
  rel=${path#brain/}
  case "$rel" in
    docs/* | *.md | LICENSE | .gitignore)
      if referenced "$rel"; then native=true; gui=true; fi ;;
    # Scripts that the gui job or the Swift app build reads, and this table.
    scripts/ci-changed-areas.sh | scripts/test-ci-changed-areas.sh | \
    scripts/check-app-icons.sh | scripts/build-module-packages.sh | \
    scripts/create-symaira-dmg.sh | *.swift)
      native=true; gui=true ;;
    # Native-only: Rust, the frozen migration evidence and other scripts. The gui
    # job never reads these, so only native jobs run for them.
    *.go | go.mod | go.sum | Makefile | Cargo.toml | Cargo.lock | rust-toolchain.toml | \
    deny.toml | cmd/* | internal/* | rust/* | migration/* | browse/* | operate/* | \
    scope/* | guard/* | fuzz/* | scripts/*)
      native=true ;;
    # Everything else, including this table, its test, the Swift sources and
    # project files, assets and unknown paths, runs all jobs.
    *) native=true; gui=true ;;
  esac
done

# An empty change set cannot prove that nothing changed.
if [ "$seen" = false ]; then
  native=true
  gui=true
  brain=true
fi

printf 'native=%s\ngui=%s\nbrain=%s\n' "$native" "$gui" "$brain"
