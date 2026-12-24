#!/usr/bin/env bash
# Generate the Ed25519 keypair that signs Vernier update manifests
# (shared/engine/updater.rkt embeds the public half).
#
#   scripts/update-keys.sh <private-key-path>
#
# The private key is written ONLY to the given path (a temp file outside
# the repository; the keys vault is its long-term home). This script never
# prints the private key: it prints the public forms to embed and the
# follow-up commands for the vault and the GitHub secret. Rotating
# requires a public-key rollout release: ship a build that trusts the new
# key before releases stop being signed with the old one.
#
# Ed25519 needs OpenSSL 3+ (macOS ships LibreSSL, which cannot do it).
set -euo pipefail

KEY_PATH="${1:?usage: update-keys.sh <private-key-path>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

OPENSSL_BIN="${OPENSSL_BIN:-}"
if [[ -z "$OPENSSL_BIN" ]]; then
  for candidate in /opt/homebrew/opt/openssl@3/bin/openssl \
                   /usr/local/opt/openssl@3/bin/openssl openssl; do
    if command -v "$candidate" >/dev/null 2>&1 \
       && "$candidate" version 2>/dev/null | grep -q "OpenSSL 3"; then
      OPENSSL_BIN="$candidate"
      break
    fi
  done
fi
[[ -n "$OPENSSL_BIN" ]] || {
  echo "error: OpenSSL 3.x required for Ed25519 (set OPENSSL_BIN)" >&2
  exit 1
}

if [[ -e "$KEY_PATH" ]]; then
  echo "error: $KEY_PATH already exists; delete it first if this is a rotation" >&2
  exit 1
fi
umask 077
"$OPENSSL_BIN" genpkey -algorithm ed25519 -out "$KEY_PATH"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
"$OPENSSL_BIN" pkey -in "$KEY_PATH" -outform DER -out "$TMP/private.der" 2>/dev/null
"$OPENSSL_BIN" pkey -in "$KEY_PATH" -pubout -outform DER -out "$TMP/public.der" 2>/dev/null
[[ "$(wc -c < "$TMP/public.der")" -eq 44 ]] || {
  echo "error: generated key is not an Ed25519 key" >&2
  exit 1
}

b64() { base64 -w0 < "$1" 2>/dev/null || base64 < "$1" | tr -d '\n'; }

echo "Private key (PEM): $KEY_PATH — move it into the keys vault now:"
echo "  <keys> set vernier UPDATE_ED25519_PRIVATE_KEY_B64 - <<<\"\$(base64 -w0 < private.der)\""
echo "  gh secret set UPDATE_ED25519_PRIVATE_KEY_B64 -R turlamai-labs/vernier < private.der.b64"
echo
echo "Public key, SPKI DER base64 — paste into shared/engine/updater.rkt"
echo "(define update-public-key-b64 \"...\"):"
echo "  $(b64 "$TMP/public.der")"
echo
echo "Public key fingerprint sha256(SPKI DER)[:16]:"
echo "  $("$OPENSSL_BIN" dgst -sha256 "$TMP/public.der" | sed -E 's/.*= *//' | cut -c1-16)"
echo "Key id: $(sed -n 's/^(define update-key-id "\([^"]*\)".*/\1/p' "$ROOT/shared/engine/updater.rkt")"
