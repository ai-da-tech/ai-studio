#!/bin/bash
# Redraws the app icon set from Packages/StudioKit/Sources/StudioArt:
#   bash scripts/render-icons.sh [preview.png]
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
swift run --package-path "$project_dir/Packages/StudioKit" studio-render-icons \
    "$project_dir/App/Assets.xcassets/AppIcon.appiconset" "$@"
