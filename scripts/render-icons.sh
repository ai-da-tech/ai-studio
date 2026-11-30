#!/bin/bash
# Makes the app icon set from the ai-da brand book's icon (../brand/icon-1024.png, next to this repository):
#   bash scripts/render-icons.sh [brand icon.png]
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
brand="${1:-$project_dir/../brand/icon-1024.png}"
swift run --package-path "$project_dir/Packages/StudioKit" studio-render-icons \
    "$brand" "$project_dir/App/Assets.xcassets/AppIcon.appiconset"
