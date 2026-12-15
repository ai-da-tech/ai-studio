#!/bin/bash
# Builds AI Studio and AI Studio Code on this Mac into disk images with their version, for oneself or to hand on:
#   bash scripts/make-dmg.sh 0.1.0            → releases/0.1.0/AIStudio-0.1.0.dmg, AIStudioCode-0.1.0.dmg, their .sha256
#   bash scripts/make-dmg.sh 0.1.0 ~/Desktop  → the same in that folder
# Release builds, signed as scripts/release.sh signs them, in build-release/ — build/, the Debug copy, is left alone.
# Nothing is published: scripts/publish-release.sh does that.
set -euo pipefail

version="${1:?Usage: scripts/make-dmg.sh <version, such as 0.1.0> [folder]}"
version="${version#v}"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "$version isn't a version such as 0.1.0." >&2; exit 1; }
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
dest="${2:-$project_dir/releases/$version}"

STUDIO_BUILD_DIR=build-release bash "$project_dir/scripts/release.sh" "$version" >/dev/null
mkdir -p "$dest"
for app in AIStudio AIStudioCode; do
    cp "$project_dir/build-release/release/$app-$version.dmg" "$project_dir/build-release/release/$app-$version.dmg.sha256" "$dest/"
done
printf '%s\n' "$dest/AIStudio-$version.dmg" "$dest/AIStudioCode-$version.dmg"
