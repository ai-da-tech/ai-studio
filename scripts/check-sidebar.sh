#!/bin/bash
# Test the main divider with local AppKit events in the Debug demo only.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${STUDIO_BUILD_DIR:-build}/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
temp="$(mktemp -d)"
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$temp"
}
trap cleanup EXIT
mkdir "$temp/demo"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioSelectProject YES -StudioDemoFolder "$temp/demo" \
    -StudioMode agents -StudioOpenTask "Task sources: GitHub issues" \
    -StudioTestDivider YES -StudioSoakReport "$temp/report" >"$temp/log" 2>&1 &
pid=$!
for ((i=0; i<25; i++)); do
    kill -0 "$pid"
    if [[ -s "$temp/report" ]]; then
        cat "$temp/report"
        LC_ALL=C awk -F '[ =]' '/^stable=true / && $6 == $8 && $4 != $8 && /cancelled=true folded=true$/ { ok=1 } END { exit !ok }' "$temp/report"
        exit 0
    fi
    sleep 1
done
echo "Sidebar drag test timed out" >&2
exit 1
