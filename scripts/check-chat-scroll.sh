#!/bin/bash
# Run the Debug demo in a graphical macOS session. Only this process is stopped.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${STUDIO_BUILD_DIR:-build}/Build/Products/Debug/AIStudio.app/Contents/MacOS/AIStudio"
if [[ ! -x "$binary" ]]; then
    echo "Build the Debug app first with bash scripts/build.sh" >&2
    exit 2
fi
glass=${STUDIO_GLASS_LEVEL:-1}
[[ "$glass" =~ ^[012]$ ]] || { echo "Choose glass level 0, 1 or 2" >&2; exit 2; }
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
reading=NO
paragraphs=90
steps=8
edits=0
history=0
chunk=160
if [[ "${1:-}" == "--history" ]]; then
    reading=YES
    history=500
    steps=2
    chunk=30
elif [[ "${1:-}" == "--reading" ]]; then
    reading=YES
    steps=2
    chunk=30
elif [[ "${1:-}" == "--long" ]]; then
    paragraphs=480
    steps=15
    chunk=96
elif [[ "${1:-}" == "--huge" ]]; then
    reading=YES
    paragraphs=5000
    edits=120
    steps=2
    chunk=1024
elif [[ $# != 0 ]]; then
    echo "Usage: bash scripts/check-chat-scroll.sh [--reading|--long|--huge|--history]" >&2
    exit 2
fi
awk -v paragraphs="$paragraphs" 'BEGIN { for (i=0;i<paragraphs;i++) print "### Check " i "\n\nSome output with a short **highlight** and `a code span` in the agent response.\n" }' > "$temp/stream.md"
"$binary" -ApplePersistenceIgnoreState YES -glass.level "$glass" -StudioDemo YES -StudioSelectProject YES -StudioDemoFolder "$temp/demo" \
    -StudioMode agents -StudioOpenTask "Task sources: GitHub issues" -StudioDemoRun live \
    -StudioTraceScroll YES -StudioTestReading "$reading" -StudioDemoSteps "$steps" -StudioDemoAnswer "$temp/stream.md" \
    -StudioDemoChunk "$chunk" -StudioDemoEdits "$edits" -StudioDemoHistory "$history" >"$temp/trace" 2>&1 &
pid=$!
# Wait for the demo to finish, including the scripted return to the newest answer.
for ((attempt=0; attempt<120; attempt++)); do
    kill -0 "$pid"
    if grep -q '^stream-finished' "$temp/trace" &&
       { [[ "$reading" != YES ]] || grep -q '^resume ' "$temp/trace"; }; then
        break
    fi
    sleep 1
done
if ! grep -q '^stream-finished' "$temp/trace"; then
    echo "Demo did not finish in 120 seconds" >&2
    exit 2
fi
sleep 2
kill -0 "$pid"
if ((history > 0)) && ! grep -q "^demo-history $history$" "$temp/trace"; then
    echo "Missing demo history of $history turns" >&2
    exit 2
fi
LC_ALL=C awk -v reading="$reading" '
    /^reading-start/ { parked=1; next }
    /^reading-end/ { parked=0; next }
    /^(opening|parked|scrolling) / { print; next }
    /^(resume|display) / {
        if ((reading == "YES") == ($1 == "resume")) {
            split($2, metric, "=")
            if (metric[1] == "frames" && metric[2]+0 > 0) measured=1
            print
        }
        next
    }
    /^scroll / {
        if (samples && height - $4 > 32) drops++
        if (samples && y - $3 > 0.1) backwards += y - $3
        if (parked) {
            if (!observed++) { start=$4; low=high=$3 }
            if ($3<low) low=$3
            if ($3>high) high=$3
            growth=$4-start
        }
        y = $3
        height = $4
        samples++
    }
    END {
        printf "samples=%d height=%.1f drops=%d backwards=%.1f\n", samples, height, drops, backwards
        if (!measured) { print "Missing display callbacks" > "/dev/stderr"; exit 2 }
        if (samples < 10 || height < 3000) exit 2
        if (reading == "YES") {
            printf "reading samples=%d growth=%.1f drift=%.1f endGap=%.1f\n", observed, growth, high-low, height-y
            if (observed < 5 || growth < 200 || high-low > 3 || height-y > 16) exit 1
        } else {
            printf "endGap=%.1f\n", height-y
            if (drops || backwards > 64 || height-y > 16) exit 1
        }
    }
' "$temp/trace"
