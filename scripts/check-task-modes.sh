#!/bin/bash
# Exercise task permission inheritance with inert calls in an isolated Debug demo.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${STUDIO_BUILD_DIR:-build-check}/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
tmp=$(mktemp -d)
mkdir "$tmp/demo"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioSelectProject YES \
    -StudioDemoFolder "$tmp/demo" -StudioOpenTask 'Task sources: GitHub issues' \
    -StudioTestTaskModes YES -StudioSoakReport "$tmp/report" >"$tmp/log" 2>&1 &
pid=$!
cleanup() {
    kill "$pid" 2>/dev/null || true
    wait "$pid" || true
    rm -rf "$tmp"
}
trap cleanup EXIT
for ((i=0;i<45;i++)); do
    if grep -qs '^task modes passed' "$tmp/report"; then
        echo 'Task modes passed'
        exit 0
    fi
    kill -0 "$pid" 2>/dev/null || break
    sleep 1
done
tail -10 "$tmp/log" >&2
exit 1
