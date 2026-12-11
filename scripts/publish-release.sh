#!/bin/bash
# Builds AI Studio and AI Studio Code on this Mac and publishes them as a GitHub release:
#   bash scripts/publish-release.sh 0.2.0
# Runs from a clean main that is pushed, so the release is what main holds: scripts/release.sh builds and signs
# both apps with "AI Studio Local Signing" (the certificate installed copies check updates against), then
# gh release create tags v<version> and uploads each app's zip and disk image with their checksums: AI Studio's here,
# AI Studio Code's in ai-da-tech/editor, where its updater looks.
set -euo pipefail

version="${1:?Usage: scripts/publish-release.sh <version, such as 0.2.0>}"
version="${version#v}"
tag="v$version"
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

fail() { echo "$1" >&2; exit 1; }

[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "$version isn't a version such as 0.2.0."
[ "$(git symbolic-ref --short HEAD)" = main ] || fail "Not on main."
[ -z "$(git status --porcelain)" ] || fail "The working tree has changes; a release is built from main as committed."
git fetch -q origin main
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || fail "main isn't the same as origin/main; push or pull first."
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null || git ls-remote --exit-code --tags origin "$tag" >/dev/null; then
    fail "$tag exists already."
fi
gh release view "$tag" -R ai-da-tech/editor >/dev/null 2>&1 && fail "$tag exists already in ai-da-tech/editor."
gh auth status >/dev/null 2>&1 || fail "gh isn't signed in; run gh auth login."

# In build-release/, as make-dmg.sh builds: build/ is the Debug copy one may be testing.
export STUDIO_BUILD_DIR="${STUDIO_BUILD_DIR:-build-release}"
bash scripts/release.sh "$version"

out="$project_dir/${STUDIO_BUILD_DIR:-build}/release"
files=()
for app in AIStudio AIStudioCode; do
    for kind in dmg zip; do
        files+=("$out/$app-$version.$kind" "$out/$app-$version.$kind.sha256")
    done
done
for file in "${files[@]}"; do [ -f "$file" ] || fail "$file wasn't made."; done

# Each app in its own repository, which is where its updater looks: AI Studio here, AI Studio Code in ai-da-tech/editor.
gh release create "$tag" --target "$(git rev-parse HEAD)" --title "AI Studio $version" --generate-notes \
    "$out/AIStudio-$version.dmg" "$out/AIStudio-$version.dmg.sha256" "$out/AIStudio-$version.zip" "$out/AIStudio-$version.zip.sha256"
gh release create "$tag" -R ai-da-tech/editor --target main --title "AI Studio Code $version" \
    --notes "AI Studio Code $version, built from ai-da-tech/ai-studio $(git rev-parse --short HEAD). Install: open AIStudioCode-$version.dmg and drag AI Studio Code to Applications." \
    "$out/AIStudioCode-$version.dmg" "$out/AIStudioCode-$version.dmg.sha256" "$out/AIStudioCode-$version.zip" "$out/AIStudioCode-$version.zip.sha256"
