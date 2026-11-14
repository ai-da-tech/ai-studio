#!/bin/bash
# Redraws the app icon set from Packages/NimbKit/Sources/NimbArt:
#   bash scripts/render-icons.sh [preview.png]
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
swift run --package-path "$project_dir/Packages/NimbKit" nimb-render-icons \
    "$project_dir/App/Assets.xcassets/AppIcon.appiconset" "$@"
