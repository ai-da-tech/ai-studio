#!/bin/bash
# Builds AI Studio and AI Studio Code on this Mac and publishes them as a GitHub release:
#   bash scripts/publish-release.sh 0.2.0
# Runs from a clean main that is pushed, so the release is what main holds: scripts/release.sh builds and signs
# both apps with "AI Studio Local Signing" (the certificate installed copies check updates against), then
# gh release create tags v<version> on main and uploads each app's zip and disk image with their checksums.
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
gh auth status >/dev/null 2>&1 || fail "gh isn't signed in; run gh auth login."

bash scripts/release.sh "$version"

out="$project_dir/build/release"
files=()
for app in AIStudio AIStudioCode; do
    for kind in dmg zip; do
        files+=("$out/$app-$version.$kind" "$out/$app-$version.$kind.sha256")
    done
done
for file in "${files[@]}"; do [ -f "$file" ] || fail "$file wasn't made."; done

gh release create "$tag" --target "$(git rev-parse HEAD)" --title "AI Studio $version" --generate-notes "${files[@]}"
