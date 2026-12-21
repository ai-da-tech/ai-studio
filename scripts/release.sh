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
bash scripts/prepare-lint.sh "$build_dir"
out="$build_dir/release"
rm -rf "$out"
mkdir -p "$out"

# The disk image's Install.command for an app: copies it to Applications, takes it out of quarantine, opens it.
# Its name is the bundle's ("AIStudio Code"), its program the executable's (AIStudioCode), which also named the bundle
# before 0.4.7: a copy under that name goes, so Applications doesn't hold the editor twice. Whether the app is open is
# asked by its bundle id: the executable also runs AI Studio's built-in MCP servers for other programs.
install_script() {
    local name="$1" program="$2" volume="$3" bundle="$4"
    cat <<SCRIPT
#!/bin/bash
# Installs $name from this disk image: copies $name.app to Applications, takes it out of quarantine (this build is
# signed on its maker's Mac, not notarized by Apple, so macOS would stop it), and opens it.
# Double-click it in Finder, or run it in Terminal: bash /Volumes/$volume/Install.command
set -euo pipefail
if [ "\$(sysctl -n hw.optional.arm64 2>/dev/null || true)" != 1 ]; then
    echo "$name requires a Mac with Apple silicon."
    exit 1
fi
app="$name.app"
earlier="/Applications/$program.app"
here="\$(cd "\$(dirname "\$0")" && pwd)"
dest="/Applications/\$app"
fresh="/Applications/.\$app.installing"
# As this user first; with an administrator's password where that isn't allowed (Applications, or a copy root owns).
as_needed() { "\$@" 2>/dev/null || sudo "\$@"; }
if [ "\$(osascript -e 'application id "$bundle" is running' 2>/dev/null)" = true ]; then
    echo "$name is open: quit it (⌘Q) and run this again."
    exit 1
fi
# The new copy goes in beside the old one first, so a failed copy leaves the old one as it was.
echo "Copying \${app} to Applications…"
as_needed rm -rf "\$fresh"
as_needed ditto "\$here/\$app" "\$fresh"
echo "Taking it out of quarantine…"
as_needed xattr -dr com.apple.quarantine "\$fresh"
as_needed rm -rf "\$dest"
as_needed mv "\$fresh" "\$dest"
if [ "\$earlier" != "\$dest" ] && [ -d "\$earlier" ]; then
    echo "Removing the copy under its earlier name, \${earlier}…"
    as_needed rm -rf "\$earlier"
fi
echo "Done: opening $name."
open "\$dest"
SCRIPT
}

# One release carries both apps at one version: AI Studio and AI Studio Code, the editor alone, each with its zip
# (what its updater takes) and its disk image.
release() {
    local scheme="$1" name="$2" bundle="$3"
    xcodebuild \
        -project AIStudio.xcodeproj \
        -scheme "$scheme" \
        -configuration Release \
        ARCHS=arm64 \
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
    if [ "$scheme" = AIStudio ]; then
        bash "$project_dir/scripts/build-trainer.sh" "$app"
    fi
    bash "$project_dir/scripts/sign.sh" "$app"
    [[ "$(lipo -archs "$app/Contents/MacOS/$scheme")" == arm64 ]] || { echo "Invalid $scheme architecture" >&2; exit 1; }
    local binary
    while IFS= read -r -d '' binary; do
        if [[ "$(file -b "$binary")" == *Mach-O* ]] && [[ "$(lipo -archs "$binary")" != arm64 ]]; then
            echo "Expected arm64 only: $binary" >&2
            exit 1
        fi
    done < <(find "$app/Contents" -type f \( -perm -111 -o -name '*.dylib' \) -print0)
    # Read whole first: grep -q would close the pipe early, and with pipefail that reads as a failure.
    local signature
    signature="$(codesign -dvv "$app" 2>&1)"
    if ! grep -q "Authority=AI Studio Local Signing" <<<"$signature"; then
        echo "$scheme.app isn't signed with AI Studio Local Signing; run scripts/make-signing-identity.sh first." >&2
        exit 1
    fi

    # The bundle under the app's name, spaces and all; the files keep the scheme's, so their links have none.
    local named="$out/named/$name.app"
    rm -rf "$out/named"
    mkdir -p "$out/named"
    ditto "$app" "$named"
    local zip="$out/$scheme-$version.zip"
    ditto -c -k --keepParent "$named" "$zip"
    (cd "$out" && shasum -a 256 "$scheme-$version.zip" > "$scheme-$version.zip.sha256")

    # The disk image: the app beside a link to Applications and Install.command, which copies it there and takes it
    # out of quarantine — the build isn't notarized, so macOS would stop it otherwise. The volume's name has no
    # spaces, so the script runs from Terminal as typed: bash /Volumes/<app>-<version>/Install.command
    local staging="$out/dmg"
    mkdir -p "$staging"
    ditto "$named" "$staging/$name.app"
    ln -s /Applications "$staging/Applications"
    local volume="$scheme-$version"
    install_script "$name" "$scheme" "$volume" "$bundle" > "$staging/Install.command"
    chmod 755 "$staging/Install.command"
    local dmg="$out/$scheme-$version.dmg"
    hdiutil create -quiet -volname "$volume" -srcfolder "$staging" -fs APFS -format ULFO -ov "$dmg"
    rm -rf "$staging" "$out/named"
    hdiutil verify -quiet "$dmg"
    (cd "$out" && shasum -a 256 "$scheme-$version.dmg" > "$scheme-$version.dmg.sha256")
    printf '\n%s\n%s\n%s\n%s\n' "$zip" "$zip.sha256" "$dmg" "$dmg.sha256"
}

release AIStudio AIStudio tech.ai-da.studio
release AIStudioCode "AIStudio Code" tech.ai-da.studio.code
