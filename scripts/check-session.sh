#!/bin/bash
# Stream a simulated agent answer while opening and closing busy terminals.
# Use --extended for two hours of sampling in a single process.
# The separate Debug build uses an in-memory project and no keychain credentials.
set -euo pipefail
cd "$(dirname "$0")/.."
seconds=180
rounds=30
if [[ $# == 1 && ${1:-} == --extended ]]; then
    seconds=7200
    rounds=1650
elif [[ $# != 0 ]]; then
    echo "Usage: bash scripts/check-session.sh [--extended]" >&2
    exit 2
fi
binary="${STUDIO_BUILD_DIR:-build-check}"/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio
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
echo "Session data: $d ($rounds rounds, $seconds seconds)"
awk 'BEGIN { for (i=0;i<500;i++) print "### Check " i "\n\nSome output with a short **highlight** and `a code span` in the agent response.\n" }' >"$d/stream.md"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioSelectProject YES -StudioDemoFolder "$d/demo" \
    -StudioMode agents -StudioOpenTask 'Task sources: GitHub issues' -StudioDemoRun live \
    -StudioTraceScroll YES -StudioDemoSteps 15 -StudioDemoAnswer "$d/stream.md" \
    -StudioDemoChunk 96 -StudioSoak "$rounds" -StudioSoakReport "$d/report" >"$d/log" 2>&1 &
pid=$!
samples=0
start=$SECONDS
while (( SECONDS - start < seconds )); do
    LC_ALL=C ps -p "$pid" -o etime=,rss=,%cpu= >>"$d/samples"
    (( samples += 1 ))
    if (( samples % 300 == 0 )); then
        tail -1 "$d/samples"
        tail -1 "$d/report"
    fi
    sleep 1
done
grep -q '^stream-finished' "$d/log"
grep -q '^soaked' "$d/report"
awk -v expected="$rounds" '
/^round / {
    count++
    if ($2 != count ":" || $3 != "terminals" || $4 != "1,") {
        print "Unexpected terminal state: " $0 > "/dev/stderr"
        failed=1
    }
}
END {
    printf "Completed %d of %d terminal rounds.\n", count, expected
    exit (failed || count != expected)
}' "$d/report"
LC_ALL=C awk '
{
    if ($2 > peak) peak=$2
    if ($3 > cpu) cpu=$3
    sum += $2 - rss[NR%30]
    load += $3 - usage[NR%30]
    rss[NR%30]=$2
    usage[NR%30]=$3
}
END {
    if (NR < 30) exit 1
    printf "Peak RSS %.1f MiB, peak CPU %.1f%%. Last 30 samples averaged %.1f MiB and %.1f%% CPU.\n", peak/1024,cpu,sum/30720,load/30
}' "$d/samples"
