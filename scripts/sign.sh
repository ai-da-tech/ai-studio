#!/bin/bash
# Signs AI Studio, or AI Studio Code, with the stable "AI Studio Local Signing" certificate:
#   bash scripts/sign.sh path/to/AIStudio.app [--debuggable]
#   bash scripts/sign.sh path/to/AIStudioCode.app [--debuggable]
#
# --debuggable (Debug builds) adds get-task-allow, without which the hardened runtime keeps a debugger
# (LLDB from VS Code or Xcode) from attaching; release copies go without it.
#
# macOS keeps microphone and screen-recording permissions for an app whose signature it recognises.
# An ad-hoc signature changes with every build, so permissions would reset after each build and update;
# a fixed certificate keeps them. Without the signing keychain the app keeps its ad-hoc signature.
# Create the keychain once with scripts/make-signing-identity.sh.
set -euo pipefail

app="${1:?Usage: scripts/sign.sh <AIStudio.app> [--debuggable]}"
debuggable="${2:-}"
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

# Each app with its own: the editor asks for no microphone, calendars or Apple Events.
case "$(basename "$app")" in
    AIStudioCode.app) entitlements="$project_dir/Config/Editor.entitlements" ;;
    *) entitlements="$project_dir/Config/AIStudio.entitlements" ;;
esac
if [ "$debuggable" = "--debuggable" ]; then
    debug_entitlements="$(mktemp -t ai-studio-entitlements).plist"
    trap 'rm -f "$debug_entitlements"' EXIT
    cp "$entitlements" "$debug_entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.get-task-allow bool true" "$debug_entitlements"
    entitlements="$debug_entitlements"
fi
trainer="$app/Contents/Helpers/llama-finetune"
if [ -f "$trainer" ]; then
    codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp=none "$trainer"
fi
codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp=none \
    --entitlements "$entitlements" "$app"
codesign --verify --deep --strict "$app"
printf 'Signature: AI Studio Local Signing (%s)\n' "$identity"
