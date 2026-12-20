#!/bin/bash
# Stream a simulated agent answer while opening and closing 30 busy terminals.
# The separate Debug build uses an in-memory project and no keychain credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
binary=build-check/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio
[[ -x "$binary" ]] || { echo "Run STUDIO_BUILD_DIR=build-check bash scripts/build.sh first" >&2; exit 1; }
d=$(mktemp -d)
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf "$d"
}
trap cleanup EXIT
mkdir "$d/demo"
awk 'BEGIN { for (i=0;i<500;i++) print "### Check " i "\n\nSome output with a short **highlight** and `a code span` in the agent response.\n" }' >"$d/stream.md"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioSelectProject YES -StudioDemoFolder "$d/demo" \
    -StudioMode agents -StudioOpenTask 'Task sources: GitHub issues' -StudioDemoRun live \
    -StudioTraceScroll YES -StudioDemoSteps 15 -StudioDemoAnswer "$d/stream.md" \
    -StudioDemoChunk 96 -StudioSoak 30 -StudioSoakReport "$d/report" >"$d/log" 2>&1 &
pid=$!
for ((i=0;i<180;i++)); do
    LC_ALL=C ps -p "$pid" -o etime=,rss=,%cpu= >>"$d/samples"
    sleep 1
done
grep -q '^stream-finished' "$d/log"
grep -q '^soaked' "$d/report"
LC_ALL=C awk '{
    if ($2 > peak) peak=$2
    if ($3 > cpu) cpu=$3
    if (NR>150) { sum+=$2; load+=$3 }
} END {
    printf "Peak RSS %.1f MiB, peak CPU %.1f%%. Last 30 samples averaged %.1f MiB and %.1f%% CPU.\n", peak/1024,cpu,sum/30720,load/30
}' "$d/samples"
