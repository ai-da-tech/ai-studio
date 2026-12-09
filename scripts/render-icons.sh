#!/bin/bash
# Makes the apps' icon sets from the ai-da brand book's icons, next to this repository: AI Studio's from
# ../brand/icon-1024.png, AI Studio Code's from ../brand/editor/icon-1024.png.
#   bash scripts/render-icons.sh [brand icon.png [editor icon.png]]
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
brand="${1:-$project_dir/../brand/icon-1024.png}"
editor="${2:-$project_dir/../brand/editor/icon-1024.png}"
swift run --package-path "$project_dir/Packages/StudioKit" studio-render-icons \
    "$brand" "$project_dir/App/Assets.xcassets/AppIcon.appiconset"
mkdir -p "$project_dir/Editor/Assets.xcassets/EditorIcon.appiconset"
cp "$project_dir/App/Assets.xcassets/Contents.json" "$project_dir/Editor/Assets.xcassets/Contents.json"
swift run --package-path "$project_dir/Packages/StudioKit" studio-render-icons \
    "$editor" "$project_dir/Editor/Assets.xcassets/EditorIcon.appiconset"
