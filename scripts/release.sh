#!/bin/bash
# Builds Release copies of AI Studio and AI Studio Code for a GitHub release, signed with "AI Studio Local Signing":
#   bash scripts/release.sh 0.2.0
# Leaves build/release/AIStudio-<version>.zip and its .sha256, the two assets the app's updater looks for
# (Packages/StudioKit/Sources/Updates), and AIStudio-<version>.dmg with its .sha256 for a first install: AI Studio
# and a link to Applications to drag it onto; and the same four as AIStudioCode-<version>.* for the editor. What
# AI Studio runs besides itself (Lima, Docker's plugins, PlantUML, the local model engine) isn't in any of them: its first run installs it from their releases (App/Components.swift).
# Installed copies take only a release signed with their own certificate, so an ad-hoc signature is refused here.
set -euo pipefail

version="${1:?Usage: scripts/release.sh <version, such as 0.2.0>}"
version="${version#v}"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

# STUDIO_BUILD_DIR keeps the release apart from build/, the Debug copy one may be testing.
build_dir="$project_dir/${STUDIO_BUILD_DIR:-build}"
out="$build_dir/release"
rm -rf "$out"
mkdir -p "$out"

# One release carries both apps at one version: AI Studio and AI Studio Code, the editor alone, each with its zip
# (what its updater takes) and its disk image.
release() {
    local scheme="$1" title="$2"
    xcodebuild \
        -project AIStudio.xcodeproj \
        -scheme "$scheme" \
        -configuration Release \
        -derivedDataPath "$build_dir" \
        CODE_SIGN_IDENTITY=- \
        CODE_SIGN_STYLE=Manual \
        DEVELOPMENT_TEAM= \
        MARKETING_VERSION="$version" \
        STUDIO_FIGMA_CLIENT_ID="${STUDIO_FIGMA_CLIENT_ID:-}" \
        STUDIO_FIGMA_CLIENT_SECRET="${STUDIO_FIGMA_CLIENT_SECRET:-}" \
        -skipPackagePluginValidation \
        build

    local app="$build_dir/Build/Products/Release/$scheme.app"
    bash "$project_dir/scripts/sign.sh" "$app"
    # Read whole first: grep -q would close the pipe early, and with pipefail that reads as a failure.
    local signature
    signature="$(codesign -dvv "$app" 2>&1)"
    if ! grep -q "Authority=AI Studio Local Signing" <<<"$signature"; then
        echo "$scheme.app isn't signed with AI Studio Local Signing; run scripts/make-signing-identity.sh first." >&2
        exit 1
    fi

    local zip="$out/$scheme-$version.zip"
    ditto -c -k --keepParent "$app" "$zip"
    (cd "$out" && shasum -a 256 "$scheme-$version.zip" > "$scheme-$version.zip.sha256")

    # The disk image: the app beside a link to Applications, compressed.
    local staging="$out/dmg"
    mkdir -p "$staging"
    ditto "$app" "$staging/$scheme.app"
    ln -s /Applications "$staging/Applications"
    local dmg="$out/$scheme-$version.dmg"
    hdiutil create -quiet -volname "$title $version" -srcfolder "$staging" -fs APFS -format ULFO -ov "$dmg"
    rm -rf "$staging"
    hdiutil verify -quiet "$dmg"
    (cd "$out" && shasum -a 256 "$scheme-$version.dmg" > "$scheme-$version.dmg.sha256")
    printf '\n%s\n%s\n%s\n%s\n' "$zip" "$zip.sha256" "$dmg" "$dmg.sha256"
}

release AIStudio "AI Studio"
release AIStudioCode "AI Studio Code"
