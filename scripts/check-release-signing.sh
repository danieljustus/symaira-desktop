#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORKFLOW="$ROOT_DIR/.github/workflows/release.yml"
README="$ROOT_DIR/README.md"

require_fixed() {
  local file="$1"
  local pattern="$2"
  local description="$3"
  if ! grep -Fq -- "$pattern" "$file"; then
    printf "missing release-signing contract: %s\n" "$description" >&2
    exit 1
  fi
}

require_fixed_count() {
  local file="$1"
  local pattern="$2"
  local minimum="$3"
  local description="$4"
  local count
  count="$(grep -Fc -- "$pattern" "$file")"
  if (( count < minimum )); then
    printf "missing release-signing contract: %s (found %s, need %s)\n" "$description" "$count" "$minimum" >&2
    exit 1
  fi
}

require_fixed "$WORKFLOW" "id-token: write" "GitHub Actions OIDC permission"
require_fixed "$WORKFLOW" "sigstore/cosign-installer@" "Cosign installation"
require_fixed "$WORKFLOW" "cosign sign-blob" "per-artifact keyless signing step"
require_fixed "$WORKFLOW" "--output-signature" "per-artifact .sig output"
require_fixed "$WORKFLOW" "--output-certificate" "per-artifact .pem output"
if grep -Eq -- "COSIGN_KEY|COSIGN_PASSWORD|--key(=|[[:space:]]|$)" "$WORKFLOW"; then
  printf "long-lived Cosign key material is forbidden in the release workflow\n" >&2
  exit 1
fi
require_fixed "$WORKFLOW" "cosign-release: v2.4.3" "separate signature and certificate support"
# Both Apple signing jobs run on the xcode-27 image, the only hosted image with
# the newest stable Xcode, which builds the Icon Composer app icon (macos-15
# with Xcode 26.0 crashed in actool, v0.13.0) and fail closed on any Xcode
# major older than 26.
require_fixed_count "$WORKFLOW" "runs-on: xcode-27" 2 "xcode-27 image for both macOS and iOS release jobs"
require_fixed_count "$WORKFLOW" "Expected Xcode 26 or newer, got:" 2 "Xcode version check in both Apple release jobs"
require_fixed "$WORKFLOW" 'codesign --force --sign "$CODESIGN_IDENTITY" --timestamp "$DMG_PATH"' "Developer ID signature on the DMG container"
require_fixed "$WORKFLOW" 'xcrun stapler validate "$DMG_PATH"' "DMG stapling validation"
require_fixed "$WORKFLOW" 'spctl --assess --type open --context context:primary-signature' "DMG Gatekeeper assessment"
require_fixed "$WORKFLOW" 'gh release download "$GITHUB_REF_NAME"' "published DMG redownload"
require_fixed "$WORKFLOW" 'test "$PUBLISHED_SHA256" = "$DMG_SHA256"' "published-byte digest verification"
# The app re-sign must keep the entitlements: `codesign --force` without
# --entitlements replaces the ones the archive embedded (microphone capture
# needs com.apple.security.device.audio-input under the hardened runtime).
require_fixed "$WORKFLOW" 'codesign --force --sign "$CODESIGN_IDENTITY" --timestamp --options runtime --entitlements Sources/SymDeskApp/SymDesk.entitlements "$APP_PATH"' "app bundle signed with --entitlements"
require_fixed "$WORKFLOW" 'codesign --force --sign "$CODESIGN_IDENTITY" --timestamp --options runtime --entitlements Sources/SymDeskApp/SymDesk.entitlements "$item"' "main executable signed with --entitlements"
require_fixed "$WORKFLOW" 'codesign -d --entitlements :- "$APP_PATH"' "post-sign entitlement check"
require_fixed "$WORKFLOW" "com.apple.security.device.audio-input" "audio-input entitlement assertion"
require_fixed "$ROOT_DIR/Sources/SymDeskApp/SymDesk.entitlements" "com.apple.security.device.audio-input" "audio-input key in the entitlements file"
if grep -Fq "app-sandbox" "$ROOT_DIR/Sources/SymDeskApp/SymDesk.entitlements"; then
  printf "the Desktop app must not be sandboxed (event taps and Accessibility insertion)\n" >&2
  exit 1
fi
# Unified release (one v* tag, Desktop and Brain): one job creates the release,
# Brain's darwin workers are signed and notarized inside it, one combined
# checksums.txt covers all nine archives and Brain keeps no release pipeline of
# its own.
count="$(grep -Fc -- "gh release create" "$WORKFLOW")"
if [ "$count" -ne 1 ]; then
  printf "missing release-signing contract: exactly one job may create the GitHub release (found %s)\n" "$count" >&2
  exit 1
fi
if grep -Fl -- "gh release create" "$ROOT_DIR"/.github/workflows/*.yml | grep -v -- "/release.yml$" >/dev/null; then
  printf "only release.yml may create GitHub releases\n" >&2
  exit 1
fi
for retired in brain/.github/workflows/release.yml brain/.github/workflows/rust-release.yml; do
  if [ -e "$ROOT_DIR/$retired" ]; then
    printf "%s must not exist: Brain is released by the root release.yml\n" "$retired" >&2
    exit 1
  fi
done
require_fixed "$WORKFLOW" 'IDENTITY: https://github.com/${{ github.repository }}/.github/workflows/release.yml@${{ github.ref }}' "cosign identity bound to the release.yml file name"
require_fixed "$WORKFLOW" "cosign verify-blob" "signature verification before publication"
require_fixed "$WORKFLOW" "com.symaira.brain.cli" "symbrain code-signing identifier"
require_fixed "$WORKFLOW" "com.symaira.browse.cli" "symbrowse code-signing identifier"
require_fixed "$WORKFLOW" "com.symaira.operate.cli" "symoperate code-signing identifier"
require_fixed "$WORKFLOW" "com.symaira.scope.cli" "symscope code-signing identifier"
require_fixed "$WORKFLOW" 'bash brain/scripts/notarize-and-verify.sh' "notarization of the bundled darwin workers"
require_fixed "$WORKFLOW" 'symoperate=$work/symoperate' "signed symoperate repackaged into the macOS symbrain archive"
require_fixed "$WORKFLOW" 'symscope=$work/symscope' "signed symscope repackaged into the macOS symbrain archive"
require_fixed "$WORKFLOW" 'python3 scripts/release/package.py checksums dist' "one combined checksums.txt"
require_fixed "$WORKFLOW" 'package.py verify-set --version "$VERSION" dist' "combined release set verification"
require_fixed "$WORKFLOW" 'set_version.py --check' "tag equals every version site"
# W2: the tap owns disabled symbrain/symbrowse stubs; the release writer must
# publish only Formula/symaira.rb so the stubs are never overwritten.
require_fixed "$WORKFLOW" 'git add Formula/symaira.rb' "only the symaira formula in its tap commit"
require_fixed_count "$WORKFLOW" "HOMEBREW_TAP_GITHUB_TOKEN" 2 "one tap token name used consistently"
for forbidden in "HOMEBREW_TAP_TOKEN" "Symaira-Brain" "symaira-brain" "Casks/symbrain.rb"; do
  if grep -Fq -- "$forbidden" "$WORKFLOW"; then
    printf "release.yml must not mention %s (Brain app DMG and symbrain cask are retired)\n" "$forbidden" >&2
    exit 1
  fi
done
# The in-app updater verifies the app ZIP against checksums.txt (A2.5 review I1):
# the app job must add both app lines, sign the file again and read it back.
require_fixed "$WORKFLOW" 'package.py add-app-checksums --version "$VERSION"' "app ZIP and DMG lines added to checksums.txt"
require_fixed "$WORKFLOW" 'package.py verify-app-checksums --version "$VERSION"' "app checksum lines verified against the published bytes"
require_fixed_count "$WORKFLOW" 'cosign verify-blob' 3 "checksums.txt signature verified in the release and again in the app job"
require_fixed "$WORKFLOW" 'gh release upload "$GITHUB_REF_NAME" --clobber "$sums/checksums.txt" "$sums/checksums.txt.sig" "$sums/checksums.txt.pem"' "extended checksums.txt re-uploaded with its signature"
require_fixed "$WORKFLOW" 'cmp "$published/$ZIP_NAME" "dist/$ZIP_NAME"' "published ZIP bytes equal the built ZIP"
require_fixed "$README" "cosign verify-blob" "consumer verification command"
require_fixed "$README" "https://token.actions.githubusercontent.com" "OIDC issuer"

printf "release-signing contract: ok\n"
