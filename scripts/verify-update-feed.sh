#!/usr/bin/env bash
# Verify a built release the way an installed Vernier will, offline, before
# anything is published:
#
#   scripts/verify-update-feed.sh <tag> <dist-dir>
#
#   1. authenticate update-manifest.json against the embedded public key
#      and key id (glaze's offline release-asset gate);
#   2. check every payload the feed names is staged next to it with the
#      signed size and SHA-256;
#   3. require every installation shape the product declares
#      (windows msi / macos dmg / linux tar.gz, all the app component);
#   4. pin the artifact URLs to the immutable release tag, never "latest".
set -euo pipefail

TAG="${1:?usage: verify-update-feed.sh <tag> <dist-dir>}"
DIST="${2:?usage: verify-update-feed.sh <tag> <dist-dir>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$(cd "$DIST" && pwd)"
native_pwd() { local w; w="$(pwd -W 2>/dev/null)" && [[ "$w" == *[A-Za-z]:* ]] && echo "$w" || pwd; }
cd "$ROOT"

PUB="$(mktemp "${TMPDIR:-/tmp}/vernier-public-XXXXXX.der")"
trap 'rm -f "$PUB"' EXIT
racket scripts/export-update-public-key.rkt "$PUB"
[[ "$(wc -c < "$PUB")" -eq 44 ]] || {
  echo "error: embedded public key is not a 44-byte Ed25519 SubjectPublicKeyInfo" >&2; exit 1; }

KEY_ID="$(sed -n 's/^(define update-key-id "\([^"]*\)".*/\1/p' shared/engine/updater.rkt)"
BASE_URL="https://github.com/turlamai-labs/vernier/releases/download/$TAG"
native_dist="$(cd "$DIST" && native_pwd)"

raco glaze verify-release-assets "$native_dist/update-manifest.json" "$native_dist" "$PUB" \
  --base-url "$BASE_URL" \
  --key-id "$KEY_ID" \
  --application-id "com.turlamai.vernier" \
  --require windows:x64:msi:app \
  --require macos:arm64:dmg:app \
  --require linux:x64:tar.gz:app \
  --json
