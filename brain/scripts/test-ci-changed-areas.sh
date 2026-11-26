#!/usr/bin/env bash
#
# Table test for brain/scripts/ci-changed-areas.sh, run by the `changes` job in
# .github/workflows/brain-ci.yml before it selects Brain jobs. Runs in a
# throwaway git repository whose brain/ directory stands in for the Brain root,
# so the "referenced" check sees real tracked files. Paths are repository
# relative (as `git diff --name-only` prints them): Brain files carry the
# brain/ prefix, everything else is Desktop or shared.
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ci-changed-areas.sh"
repo="$(mktemp -d)"
trap 'rm -rf "$repo"' EXIT

cd "$repo"
git init -q
mkdir -p brain/docs/adr brain/internal/x brain/scripts brain/Sources/A crates/x
echo "# guide" > brain/docs/adr/guide.md
echo "# unreferenced" > brain/docs/adr/lonely.md
echo "see docs/adr/guide.md" > brain/scripts/uses-doc.sh
echo "see README.md" > brain/scripts/uses-readme.sh
echo "readme" > brain/README.md
echo "package x" > brain/internal/x/x.go
echo "swift" > brain/Sources/A/A.swift
# A Desktop file with the same name must not make a Brain document count as code.
echo "see docs/adr/lonely.md" > crates/x/uses-brain-doc.sh
git add -A
git -c user.name=test -c user.email=test@example.invalid commit -q -m fixture

failures=0
export CI_AREAS_BRAIN_DIR="$repo/brain"

# expect "<native> <gui> <brain>" <changed path>...
expect() {
  local want="$1"; shift
  local got
  got="$(printf '%s\n' "$@" | "$script" | sed -n 's/^[a-z]*=//p' | tr '\n' ' ' | sed 's/ $//')"
  if [ "$got" != "$want" ]; then
    printf 'FAIL [%s]: want "%s", got "%s"\n' "$*" "$want" "$got" >&2
    failures=$((failures + 1))
  fi
}

# Empty change set and unknown paths under brain/ cannot skip anything.
expect "true true true"
expect "true true true" brain/foo/unknown.txt
expect "true true true" brain/.gitattributes
expect "true true true" brain/scripts/ci-changed-areas.sh
expect "true true true" brain/scripts/test-ci-changed-areas.sh
expect "true true true" brain/scripts/check-app-icons.sh
expect "true true true" brain/Sources/A/A.swift
expect "true true true" brain/Tests/SymBrainCoreTests/X.swift
expect "true true true" brain/project.yml
expect "true true true" brain/assets/app-icon/AppIcon.icon/icon.json
expect "true true true" brain/SymBrain.xcodeproj/project.pbxproj
expect "true true true" brain/.github/tests/test_make_gate.py

# The Brain workflows in the repository root are CI wiring: every Brain job.
expect "true true true" .github/workflows/brain-ci.yml
expect "true true true" .github/workflows/brain-browse-daemon-native.yml

# A5a-2: the Core sources and tests now live in the Desktop root. They run the
# Core gui check but not the Brain Rust jobs.
expect "false true false" Sources/SymBrainCore/VaultClient.swift
expect "false true false" Tests/SymBrainCoreTests/VaultPromptLifecycleTests.swift
expect "false true false" project.yml
expect "false false false" Sources/SymDeskApp/SymDeskApp.swift

# Native-only paths keep native jobs and skip the gui job.
expect "true false true" brain/internal/x/x.go
expect "true false true" brain/go.mod
expect "true false true" brain/rust-toolchain.toml
expect "true false true" brain/Makefile
expect "true false true" brain/rust/symbrain-cli/src/main.rs
expect "true false true" brain/migration/evidence/a.json
expect "true false true" brain/scripts/rust-differential.py
expect "true false true" brain/browse/crates/x/src/lib.rs

# The root Cargo workspace files hold Brain's crates too: native Brain jobs, no Xcode job.
expect "true false true" Cargo.toml
expect "true false true" Cargo.lock
expect "true false true" rust-toolchain.toml
expect "true false true" deny.toml
expect "true false true" .cargo/audit.toml
expect "true false true" Cargo.lock crates/x/src/lib.rs

# Inert Brain documentation skips every macOS job; non-macOS Brain jobs still run.
expect "false false true" brain/docs/adr/lonely.md
expect "false false true" brain/LICENSE
expect "false false true" brain/docs/adr/lonely.md brain/CHANGELOG.md

# Desktop and shared repository files never trigger a Brain job.
expect "false false false" crates/x/src/lib.rs
expect "false false false" Sources/SymDeskApp/App.swift
expect "false false false" README.md
expect "false false false" .github/workflows/ci.yml
expect "false false false" .github/workflows/release.yml
expect "false false false" .github/workflows/container.yml
expect "false false false" .github/dependabot.yml
expect "false false false" .github/ISSUE_TEMPLATE/bug.yml
expect "false false false" docs/brain.md crates/x/src/lib.rs

# Inert Brain paths that are referenced by Brain code count as code; a reference
# from a Desktop file does not.
expect "true true true" brain/docs/adr/guide.md
expect "true true true" brain/README.md

# One unknown Brain path in a mixed set forces everything; Desktop paths in the
# set neither add nor hide anything.
expect "true true true" brain/docs/adr/lonely.md brain/foo/unknown.txt
expect "true false true" brain/docs/adr/lonely.md brain/internal/x/x.go
expect "true false true" crates/x/src/lib.rs brain/internal/x/x.go
expect "false false true" crates/x/src/lib.rs brain/docs/adr/lonely.md

if [ "$failures" -ne 0 ]; then
  exit 1
fi
echo "ci-changed-areas: all cases passed"
