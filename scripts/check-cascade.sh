#!/bin/bash
# Exercise two parallel branches and their join with inert calls in an isolated Debug demo.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${STUDIO_BUILD_DIR:-build-check}/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
tmp=$(mktemp -d)
mkdir "$tmp/demo"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioSelectProject YES \
    -StudioDemoFolder "$tmp/demo" -StudioOpenTask 'Task sources: GitHub issues' \
    -StudioTestCascade YES -StudioSoakReport "$tmp/report" >"$tmp/log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    rm -rf "$tmp"
}
trap cleanup EXIT
for ((i=0;i<45;i++)); do
    if grep -qs '^cascade passed' "$tmp/report"; then
        echo 'Cascade passed'
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
cat "$tmp/report" 2>/dev/null || true
tail -10 "$tmp/log" >&2
exit 1
