#!/bin/bash
# Exercise both interruption points locally, without credentials or network requests.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/bin"
cp "$(dirname "$0")/publish-release.sh" "$tmp/scripts/"
cd "$tmp"
export PATH="$tmp/bin:$PATH" STUDIO_RELEASE_SKIP_TESTS=1
cat >bin/git <<'GIT'
#!/bin/bash
case "$1" in
    symbolic-ref) echo main ;;
    rev-parse) [[ "$2" != -q ]] || exit 1; echo abc ;;
    ls-remote) exit 2 ;;
esac
GIT
cat >scripts/release.sh <<'BUILD'
set -eu
mkdir -p build-release/release
cd build-release/release
for f in AIStudio{,Code}-"$1".{zip,dmg}; do echo "$f" >"$f"; shasum -a 256 "$f" >"$f.sha256"; done
BUILD
cat >bin/gh <<'GH'
#!/bin/bash
set -eu
case "$1" in
    auth) exit 0 ;;
    api)
        if [[ "$2" = */commits/* ]]; then echo abc; exit 0; fi
        repo=$(echo "$2" | cut -d/ -f3)
        asset=$(echo "$5" | cut -d'"' -f2)
        if [[ -e "$repo/$asset" ]]; then echo "sha256:$(shasum -a 256 "$repo/$asset" | awk '{print $1}')"; fi
        exit 0 ;;
esac
repo=${5##*/}
case "$2" in
    create) mkdir "$repo"; echo true >"$repo/draft"; echo "$7" >"$repo/target" ;;
    view)
        [[ -d "$repo" ]] || exit 1
        case "${7:-}" in
            isDraft) cat "$repo/draft" ;;
            targetCommitish) cat "$repo/target" ;;
            databaseId) echo 1 ;;
        esac ;;
    upload)
        [[ ! -e "$repo/${6##*/}" ]] || exit 9
        if [[ "$6" = *Code*.zip && ! -e interrupted ]]; then touch interrupted; exit 7; fi
        cp "$6" "$repo/" ;;
    edit)
        if [[ "$repo" = editor && ! -e retry ]]; then touch retry; exit 8; fi
        echo false >"$repo/draft" ;;
    *) exit 99 ;;
esac
GH
chmod +x bin/*
bash scripts/publish-release.sh 1.2.3 && exit 1 || [[ $? = 7 ]]
[[ "$(cat ai-studio/draft)" = true ]]
bash scripts/publish-release.sh 1.2.3 --resume && exit 1 || [[ $? = 8 ]]
[[ "$(cat ai-studio/draft)" = false && "$(cat editor/draft)" = true ]]
bash scripts/publish-release.sh 1.2.3 --resume
[[ "$(cat editor/draft)" = false ]]
echo damaged >editor/AIStudioCode-1.2.3.zip
if bash scripts/publish-release.sh 1.2.3 --resume 2>error; then exit 1; fi
grep -q 'conflicting asset' error
echo "Release resume checks passed."
