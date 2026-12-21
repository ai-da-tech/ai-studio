#!/bin/bash
# Builds a Debug copy of AI Studio into build/:
#   bash scripts/build.sh
# or of AI Studio Code, the editor alone (code, Git, terminal, runs and the debugger), from the same sources:
#   STUDIO_SCHEME=AIStudioCode bash scripts/build.sh
# or elsewhere, so a check build doesn't replace the copy that is running from build/ — macOS takes a rebuilt
# app for another one and asks again for each Keychain item it opens:
#   STUDIO_BUILD_DIR=build-check bash scripts/build.sh
# A copy built elsewhere than build/ gets a bundle ID of its own (tech.ai-da.studio.check, …code.check): it keeps
# its own settings, menu bar item and permissions instead of sharing the user's copy's.
# AI Studio's own Figma OAuth app goes in from STUDIO_FIGMA_CLIENT_ID and STUDIO_FIGMA_CLIENT_SECRET when they are
# set; never committed. Without them Figma is signed in to with a token or the user's own app.
set -euo pipefail
# -skipPackagePluginValidation: CodeEditSourceEditor runs SwiftLint (lukepistrol/SwiftLintPlugin) as a build
# plugin on its own code; xcodebuild would otherwise wait for it to be trusted by hand. Decided 2026-11-23.

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"
build_dir="${STUDIO_BUILD_DIR:-build}"
scheme="${STUDIO_SCHEME:-AIStudio}"
id_suffix=""
[ "$build_dir" = "build" ] || id_suffix=".check"

bash scripts/prepare-lint.sh "$build_dir"
xcodebuild \
    -project AIStudio.xcodeproj \
    -scheme "$scheme" \
    -configuration Debug \
    ARCHS=arm64 \
    -derivedDataPath "$build_dir" \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    STUDIO_ID_SUFFIX="$id_suffix" \
    STUDIO_FIGMA_CLIENT_ID="${STUDIO_FIGMA_CLIENT_ID:-}" \
    STUDIO_FIGMA_CLIENT_SECRET="${STUDIO_FIGMA_CLIENT_SECRET:-}" \
    -skipPackagePluginValidation \
    build

app="$project_dir/$build_dir/Build/Products/Debug/$scheme.app"
if [ "$scheme" = AIStudio ] && [ "${STUDIO_BUILD_TRAINER:-0}" = 1 ]; then
    bash "$project_dir/scripts/build-trainer.sh" "$app"
fi
bash "$project_dir/scripts/sign.sh" "$app" --debuggable
printf '\nApp: %s\n' "$app"
