#!/bin/bash
# Builds a Release copy of AI Studio for a GitHub release, signed with "AI Studio Local Signing":
#   bash scripts/release.sh 0.2.0
# Leaves build/release/AIStudio-<version>.zip and its .sha256, the two assets the app's updater looks for
# (Packages/StudioKit/Sources/Updates), and AIStudio-<version>.dmg with its .sha256 for a first install: AI Studio
# and a link to Applications to drag it onto. What AI Studio runs besides itself (Lima, Docker's plugins, PlantUML,
# the local model engine) isn't in either: its first run installs it from their releases (App/Components.swift).
# Installed copies take only a release signed with their own certificate, so an ad-hoc signature is refused here.
set -euo pipefail

version="${1:?Usage: scripts/release.sh <version, such as 0.2.0>}"
version="${version#v}"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

xcodebuild \
    -project AIStudio.xcodeproj \
    -scheme AIStudio \
    -configuration Release \
    -derivedDataPath build \
    CODE_SIGN_IDENTITY=- \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM= \
    MARKETING_VERSION="$version" \
    -skipPackagePluginValidation \
    build

app="$project_dir/build/Build/Products/Release/AIStudio.app"
bash "$project_dir/scripts/sign.sh" "$app"
# Read whole first: grep -q would close the pipe early, and with pipefail that reads as a failure.
signature="$(codesign -dvv "$app" 2>&1)"
if ! grep -q "Authority=AI Studio Local Signing" <<<"$signature"; then
    echo "AIStudio.app isn't signed with AI Studio Local Signing; run scripts/make-signing-identity.sh first." >&2
    exit 1
fi

out="$project_dir/build/release"
rm -rf "$out"
mkdir -p "$out"
zip="$out/AIStudio-$version.zip"
ditto -c -k --keepParent "$app" "$zip"
(cd "$out" && shasum -a 256 "AIStudio-$version.zip" > "AIStudio-$version.zip.sha256")

# The disk image: the app beside a link to Applications, compressed.
staging="$out/dmg"
mkdir -p "$staging"
ditto "$app" "$staging/AIStudio.app"
ln -s /Applications "$staging/Applications"
dmg="$out/AIStudio-$version.dmg"
hdiutil create -quiet -volname "AI Studio $version" -srcfolder "$staging" -fs APFS -format ULFO -ov "$dmg"
rm -rf "$staging"
hdiutil verify -quiet "$dmg"
(cd "$out" && shasum -a 256 "AIStudio-$version.dmg" > "AIStudio-$version.dmg.sha256")
printf '\n%s\n%s\n%s\n%s\n' "$zip" "$zip.sha256" "$dmg" "$dmg.sha256"
