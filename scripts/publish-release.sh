#!/bin/bash
# Builds AI Studio and AI Studio Code on this Mac and publishes them as a GitHub release:
#   bash scripts/publish-release.sh 0.2.0
# Retry an interrupted upload with the same version and --resume. This reuses the saved,
# checksum-verified artifacts for the same commit, never replacing an existing asset.
# Runs from a clean main that is pushed, so the release is what main holds: scripts/release.sh builds and signs
# both apps with "AI Studio Local Signing" (the certificate installed copies check updates against), then
# gh release create tags v<version> and uploads each app's zip and disk image with their checksums: AI Studio's here,
# AI Studio Code's in ai-da-tech/editor, where its updater looks. The disk images are kept on this Mac in releases/<version>/.
set -euo pipefail

# Without a version (or with an unexpanded editor input), the next patch after the latest v* tag.
version="${1:-}"
if [[ -z "$version" || "$version" = *'${'* || "$version" = --resume ]]; then
    [[ "$version" = --resume ]] && set -- "" --resume
    git -C "$(dirname "$0")/.." fetch -q --tags origin || true
    latest=$(git -C "$(dirname "$0")/.." tag --list 'v*' --sort=-v:refname | head -1)
    [[ -n "$latest" ]] || { echo "No earlier tag; give a version, such as 0.2.0." >&2; exit 1; }
    latest="${latest#v}"
    if [[ "${2:-}" = --resume ]]; then version="$latest"; else version="${latest%.*}.$(( ${latest##*.} + 1 ))"; fi
    echo "Version $version"
fi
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
gh auth status >/dev/null 2>&1 || fail "gh isn't signed in; run gh auth login."
kept="$project_dir/releases/$version"
commit=$(git rev-parse HEAD)
resume="${2:-}"
[[ $# -le 2 && ( -z "$resume" || "$resume" = --resume ) ]] || fail "Expected a version and optional --resume."
if [[ "$resume" = --resume ]]; then
    [[ -f "$kept/commit" && "$(cat "$kept/commit")" = "$commit" ]] || fail "No saved release for this commit."
else
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null || git ls-remote --exit-code --tags origin "$tag" >/dev/null; then
        fail "$tag exists already. Use --resume for an interrupted upload."
    fi
    for repo in ai-da-tech/ai-studio ai-da-tech/editor; do
        gh release view "$tag" -R "$repo" >/dev/null 2>&1 && fail "$tag exists in $repo. Use --resume for an interrupted upload."
    done
    [[ ! -e "$kept/commit" ]] || fail "Release already prepared. Use --resume."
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

    [[ "$(git rev-parse HEAD)" = "$commit" && -z "$(git status --porcelain)" ]] || fail "Sources changed while building."
    mkdir -p "$kept"
    cp "$project_dir/$STUDIO_BUILD_DIR/release/"* "$kept/"
    printf '%s\n' "$commit" > "$kept/commit"
fi
for app in AIStudio AIStudioCode; do
    for kind in dmg zip; do
        file="$app-$version.$kind"
        [[ -s "$kept/$file" && -s "$kept/$file.sha256" ]] || fail "Missing $file or checksum."
        (cd "$kept" && [[ "$(shasum -a 256 "$file")" = "$(cat "$file.sha256")" ]]) || fail "Checksum mismatch for $file."
    done
done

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

Requires macOS 26 or later on Apple silicon (arm64 only).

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

# Stage both drafts before publishing either. An interrupted upload can leave a
# draft with only some assets, or one finished release and one draft.
asset_digest() {
    local repo="$1" release_id="$2" asset="$3"
    gh api "repos/$repo/releases/$release_id/assets" --paginate --jq ".[] | select(.name == \"$asset\") | (.digest // \"unknown\")"
}

prepare_release() {
    local repo="$1" app="$2" name="$3" target="$4" notes extra asset digest remote draft release_id
    notes="$(install_notes "$app" "$name")"
    extra=(--draft)
    if [[ "$app" = AIStudio ]]; then
        extra+=(--generate-notes)
    else
        notes="$notes

AIStudio Code $version is built from ai-da-tech/ai-studio $commit."
    fi
    if ! gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
        gh release create "$tag" -R "$repo" --target "$target" --title "$name $version" \
            --notes "$notes" "${extra[@]}"
    elif [[ "$resume" != --resume ]]; then
        fail "Unexpected existing release in $repo."
    fi
    draft=$(gh release view "$tag" -R "$repo" --json isDraft --jq '.isDraft')
    if [[ "$app" = AIStudio && "$draft" = false ]]; then
        [[ "$(gh api "repos/$repo/commits/$tag" --jq .sha)" = "$commit" ]] || fail "Tag points to another commit."
    elif [[ "$draft" = true ]]; then
        [[ "$(gh release view "$tag" -R "$repo" --json targetCommitish --jq .targetCommitish)" = "$target" ]] || fail "Unexpected draft target."
    fi
    release_id=$(gh release view "$tag" -R "$repo" --json databaseId --jq .databaseId)
    for asset in "$app-$version".{dmg,dmg.sha256,zip,zip.sha256}; do
        digest="sha256:$(shasum -a 256 "$kept/$asset" | awk '{print $1}')"
        remote=$(asset_digest "$repo" "$release_id" "$asset")
        if [[ -z "$remote" && "$draft" = true ]]; then
            gh release upload "$tag" -R "$repo" "$kept/$asset"
            remote=$(asset_digest "$repo" "$release_id" "$asset")
        fi
        if [[ "$remote" != "$digest" ]]; then
            fail "Missing or conflicting asset $repo/$asset. Existing assets were left intact."
        fi
    done
}
prepare_release ai-da-tech/ai-studio AIStudio AIStudio "$commit"
prepare_release ai-da-tech/editor AIStudioCode "AIStudio Code" main
for repo in ai-da-tech/ai-studio ai-da-tech/editor; do
    draft=$(gh release view "$tag" -R "$repo" --json isDraft --jq '.isDraft')
    if [[ "$draft" = true ]]; then gh release edit "$tag" -R "$repo" --draft=false; fi
done

# Retain earlier releases unless cleanup was requested. Never delete unrelated directories.
if [[ "${STUDIO_RELEASE_PRUNE:-0}" = 1 ]]; then
    for old in "$project_dir/releases"/*; do
        if [[ -f "$old/commit" && "$(basename "$old")" =~ ^[0-9]+(\.[0-9]+)+$ && "$(basename "$old")" != "$version" ]]; then
            rm -rf "$old"
        fi
    done
fi
echo "Kept: $kept"
