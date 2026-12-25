#!/bin/bash
# Exercise signed upgrades and restoration without launching or replacing installed applications.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# != 2 || ! $1 =~ ^[0-9]+(\.[0-9]+)+$ || ! $2 =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
    echo "Usage: bash scripts/check-local-update.sh <previous version> <new version>" >&2
    exit 2
fi
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
for product in AIStudio AIStudioCode; do
    fixture="$root/$product"
    mkdir -p "$fixture/installed" "$fixture/release"
    for version in "$1" "$2"; do
        (cd "releases/$version" && shasum -a 256 -c "$product-$version.zip.sha256")
    done
    ditto -x -k "releases/$1/$product-$1.zip" "$fixture/installed"
    cp "releases/$2/$product-$2.zip"{,.sha256} "$fixture/release/"
    STUDIO_UPDATE_E2E="$fixture" STUDIO_UPDATE_RESTORE=1 swift test --package-path Packages/StudioKit \
        --filter anOlderCopyIsReplacedByTheRelease 2>&1 | tee "$fixture/test.log"
    grep -q 'anOlderCopyIsReplacedByTheRelease() passed' "$fixture/test.log"
    echo "$product $1 → $2 → $1 verified"
done
