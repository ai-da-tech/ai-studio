#!/bin/bash
# Builds a Debug copy of AI Studio into build/:
#   bash scripts/build.sh
set -euo pipefail
# -skipPackagePluginValidation: CodeEditSourceEditor runs SwiftLint (lukepistrol/SwiftLintPlugin) as a build
# plugin on its own code; xcodebuild would otherwise wait for it to be trusted by hand. Decided 2026-11-23.

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

xcodebuild \
    -project AIStudio.xcodeproj \
    -scheme AIStudio \
    -configuration Debug \
    -derivedDataPath build \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    -skipPackagePluginValidation \
    build

app="$project_dir/build/Build/Products/Debug/AIStudio.app"
bash "$project_dir/scripts/sign.sh" "$app" --debuggable
printf '\nApp: %s\n' "$app"
