#!/bin/bash
# Builds AI Studio and AI Studio Code on this Mac and publishes them as a GitHub release:
#   bash scripts/publish-release.sh 0.2.0
# Runs from a clean main that is pushed, so the release is what main holds: scripts/release.sh builds and signs
# both apps with "AI Studio Local Signing" (the certificate installed copies check updates against), then
# gh release create tags v<version> and uploads each app's zip and disk image with their checksums: AI Studio's here,
# AI Studio Code's in ai-da-tech/editor, where its updater looks. The disk images are kept on this Mac in releases/<version>/.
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

# The core tests first: a release isn't made over a failing one (CI runs by hand only). STUDIO_RELEASE_SKIP_TESTS=1
# skips them, for a release whose tests have just run.
if [ "${STUDIO_RELEASE_SKIP_TESTS:-0}" != 1 ]; then
    echo "Running the core tests…"
    swift test --package-path Packages/StudioKit >"${TMPDIR:-/tmp}/ai-studio-release-tests.log" 2>&1 \
        || fail "The core tests failed; see ${TMPDIR:-/tmp}/ai-studio-release-tests.log."
fi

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

# Kept next to the code (releases/ is ignored by git), as make-dmg.sh keeps them.
kept="$project_dir/releases/$version"
mkdir -p "$kept"
for app in AIStudio AIStudioCode; do cp "$out/$app-$version.dmg" "$out/$app-$version.dmg.sha256" "$kept/"; done

# What a release page says about installing an app; GitHub's list of changes follows it on AIStudio's.
install_notes() {
    local app="$1" name="$2" earlier=""
    if [ "$app" != "$name" ]; then
        earlier="
If **$app.app** from before 0.4.7 is in Applications, delete it: it's this app under its earlier name.
Install.command does that for you.
"
    fi
    cat <<NOTES
## Install $name $version

Needs macOS 26 (Apple silicon or Intel).

1. Download \`$app-$version.dmg\` and open it.
2. Double-click **Install.command**: it copies $name to Applications, takes it out of quarantine and opens it.
   If macOS won't open the script itself, run it in Terminal instead:
   \`\`\`
   bash /Volumes/$app-$version/Install.command
   \`\`\`
   (If Finder shows the disk under another name, such as \`$app-$version 1\`, use that.) It asks for an
   administrator's password only where it's needed. Quit $name first if it's open.

Or drag **$name** to Applications yourself and take it out of quarantine in Terminal:
\`\`\`
xattr -dr com.apple.quarantine "/Applications/$name.app"
\`\`\`
— or, the first time macOS stops it, choose **Open Anyway** in System Settings → Privacy & Security.
$earlier
Why quarantine: the build is signed on its maker's Mac with a local certificate, not notarized by Apple, so macOS stops
any downloaded copy until it's let through. After the first install $name updates itself from these releases
(\`$app-$version.zip\` is what its updater takes). Each file's SHA-256 is in its \`.sha256\`.

The apps are named **AIStudio** and **AIStudio Code**.
NOTES
}

# Each app in its own repository, which is where its updater looks: AI Studio here, AI Studio Code in ai-da-tech/editor.
gh release create "$tag" --target "$(git rev-parse HEAD)" --title "AIStudio $version" --generate-notes \
    --notes "$(install_notes AIStudio AIStudio)" \
    "$out/AIStudio-$version.dmg" "$out/AIStudio-$version.dmg.sha256" "$out/AIStudio-$version.zip" "$out/AIStudio-$version.zip.sha256"
gh release create "$tag" -R ai-da-tech/editor --target main --title "AIStudio Code $version" \
    --notes "$(install_notes AIStudioCode "AIStudio Code")

AIStudio Code $version is built from ai-da-tech/ai-studio $(git rev-parse --short HEAD): the editor alone — code, Git, terminal, runs, debugger." \
    "$out/AIStudioCode-$version.dmg" "$out/AIStudioCode-$version.dmg.sha256" "$out/AIStudioCode-$version.zip" "$out/AIStudioCode-$version.zip.sha256"
