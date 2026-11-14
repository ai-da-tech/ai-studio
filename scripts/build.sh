#!/bin/bash
# Builds a Debug copy of Nimb into build/:
#   bash scripts/build.sh
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

xcodebuild \
    -project Nimb.xcodeproj \
    -scheme Nimb \
    -configuration Debug \
    -derivedDataPath build \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    build

app="$project_dir/build/Build/Products/Debug/Nimb.app"
bash "$project_dir/scripts/sign.sh" "$app"
printf '\nApp: %s\n' "$app"
