#!/bin/bash
# Signs AI Studio with the stable "AI Studio Local Signing" certificate:
#   bash scripts/sign.sh path/to/AIStudio.app
#
# macOS keeps microphone and screen-recording permissions for an app whose signature it recognises.
# An ad-hoc signature changes with every build, so permissions would reset after each build and update;
# a fixed certificate keeps them. Without the signing keychain the app keeps its ad-hoc signature.
# Create the keychain once with scripts/make-signing-identity.sh.
set -euo pipefail

app="${1:?Usage: scripts/sign.sh <AIStudio.app>}"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
keychain="${STUDIO_SIGNING_KEYCHAIN:-$HOME/Library/Application Support/AI Studio Signing/signing.keychain-db}"
password="${STUDIO_SIGNING_KEYCHAIN_PASSWORD:-studio-local}"

if [ ! -f "$keychain" ]; then
    printf 'Signature: ad hoc (no %s)\n' "$keychain"
    exit 0
fi

security unlock-keychain -p "$password" "$keychain"
identity="$(security find-identity -p codesigning "$keychain" | awk '/AI Studio Local Signing/ {print $2; exit}')"
if [ -z "$identity" ]; then
    printf 'Signature: ad hoc (no AI Studio Local Signing certificate in %s)\n' "$keychain"
    exit 0
fi

codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp=none \
    --entitlements "$project_dir/Config/AIStudio.entitlements" "$app"
codesign --verify --deep --strict "$app"
printf 'Signature: AI Studio Local Signing (%s)\n' "$identity"
