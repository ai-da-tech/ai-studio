#!/bin/bash
# Signs Nimb with the stable "Nimb Local Signing" certificate:
#   bash scripts/sign.sh path/to/Nimb.app
#
# macOS keeps microphone and screen-recording permissions for an app whose signature it recognises.
# An ad-hoc signature changes with every build, so permissions would reset after each build and update;
# a fixed certificate keeps them. Without the signing keychain the app keeps its ad-hoc signature.
# Create the keychain once with scripts/make-signing-identity.sh.
set -euo pipefail

app="${1:?Usage: scripts/sign.sh <Nimb.app>}"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
keychain="${NIMB_SIGNING_KEYCHAIN:-$HOME/Library/Application Support/Nimb Signing/signing.keychain-db}"
password="${NIMB_SIGNING_KEYCHAIN_PASSWORD:-nimb-local}"

if [ ! -f "$keychain" ]; then
    printf 'Signature: ad hoc (no %s)\n' "$keychain"
    exit 0
fi

security unlock-keychain -p "$password" "$keychain"
identity="$(security find-identity -p codesigning "$keychain" | awk '/Nimb Local Signing/ {print $2; exit}')"
if [ -z "$identity" ]; then
    printf 'Signature: ad hoc (no Nimb Local Signing certificate in %s)\n' "$keychain"
    exit 0
fi

codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp=none \
    --entitlements "$project_dir/Config/Nimb.entitlements" "$app"
codesign --verify --deep --strict "$app"
printf 'Signature: Nimb Local Signing (%s)\n' "$identity"
