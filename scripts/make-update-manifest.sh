#!/usr/bin/env bash
# Build and sign update-manifest.json for a Vernier release.
#
#   scripts/make-update-manifest.sh <tag> <dist-dir> [key-path]
#
#   <tag>       release tag, e.g. v0.1.0 (must match VERSION)
#   <dist-dir>  directory holding the release payloads the pipeline built
#   <key-path>  Ed25519 private key: PKCS#8 DER (base64-decoded
#               UPDATE_ED25519_PRIVATE_KEY_B64, what CI passes) or PEM.
#               Env fallbacks: UPDATE_KEY_PATH, then the keys vault.
#
# The signing, schema validation and trust-root guard live in
# scripts/make-update-manifest.rkt; this wrapper only normalizes the key
# material (PEM -> DER, OpenSSL 3) and the paths for the host OS.
set -euo pipefail

TAG="${1:?usage: make-update-manifest.sh <tag> <dist-dir> [key-path]}"
DIST="${2:?usage: make-update-manifest.sh <tag> <dist-dir> [key-path]}"
KEY="${3:-${UPDATE_KEY_PATH:-}}"
# pwd -W (Git Bash) yields a Windows path Racket can open; elsewhere pwd.
native_pwd() { local w; w="$(pwd -W 2>/dev/null)" && [[ "$w" == *[A-Za-z]:* ]] && echo "$w" || pwd; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && native_pwd)"
DIST="$(cd "$DIST" && native_pwd)"
if [[ -n "$KEY" ]]; then
  KEY="$(cd "$(dirname "$KEY")" && native_pwd)/$(basename "$KEY")"
fi
cd "$ROOT"

if [[ -z "$KEY" ]]; then
  VAULT="${KEYS_VAULT:-$HOME/Sync/Keys/keys}"
  [[ -x "$VAULT" ]] || { echo "error: no signing key (pass a key path or set UPDATE_KEY_PATH)" >&2; exit 1; }
  KEY="$(mktemp "${TMPDIR:-/tmp}/vernier-key-XXXXXX")"
  trap 'rm -f "$KEY"' EXIT
  "$VAULT" get vernier UPDATE_ED25519_PRIVATE_KEY_B64 | base64 -d > "$KEY"
fi

if head -c 30 "$KEY" | grep -q "BEGIN"; then
  # PEM input needs OpenSSL 3 (macOS ships LibreSSL, which cannot do Ed25519)
  OPENSSL_BIN="${OPENSSL_BIN:-openssl}"
  "$OPENSSL_BIN" version | grep -q "OpenSSL 3" || {
    echo "error: OpenSSL 3.x required for PEM keys (or pass DER)" >&2; exit 1; }
  KEY_DER="$(mktemp "${TMPDIR:-/tmp}/vernier-key-XXXXXX.der")"
  trap 'rm -f "$KEY" "$KEY_DER"' EXIT
  "$OPENSSL_BIN" pkey -in "$KEY" -outform DER -out "$KEY_DER"
else
  KEY_DER="$KEY"
fi

racket scripts/make-update-manifest.rkt "$TAG" "$DIST" "$KEY_DER"
