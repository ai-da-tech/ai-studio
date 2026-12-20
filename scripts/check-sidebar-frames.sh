#!/bin/bash
# Time the sidebar shortcut in a Debug demo on an unlocked Mac. Leave the window visible.
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/${STUDIO_BUILD_DIR:-build-check}/Build/Products/Debug/AIStudio.app"
binary="$app/Contents/MacOS/AIStudio"
cycles="${1:-24}"
[[ -x "$binary" && "$cycles" =~ ^[1-9][0-9]?$ ]] || { echo "Build the Debug app first and choose 1–99 cycles." >&2; exit 2; }
report_dir="$(mktemp -d)"
echo "Reports: $report_dir"
pid=""
stop_demo() {
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" || true
        pid=""
    fi
}
trap stop_demo EXIT
for level in 1 0; do
    report="$report_dir/glass-$level"
    touch "$report"
    "$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -AppleLanguages '(ru)' -StudioSelectProject YES \
        -StudioOpenTask 'Task sources: GitHub issues' -StudioDemoLong 40 \
        -StudioSidebarCycle "$cycles" -StudioSoakReport "$report" -glass.level "$level" >"$report.log" 2>&1 &
    pid=$!
    sleep 3
    kill -0 "$pid"
    # A previous launch may have closed the main window before quitting.
    open -a "$app"
    for ((i=0; i<cycles*4+30; i++)); do
        if grep -q '^frames=' "$report"; then break; fi
        kill -0 "$pid"
        sleep 1
    done
    if ! grep -q '^frames=[1-9]' "$report"; then
        echo "No display samples for glass level $level. Check the visible window and $report.log." >&2
        exit 1
    fi
    if ! grep -q " callbacks=$((cycles * 2)) " "$report"; then
        echo "Missing first display callbacks. Check the visible window and rebuild Debug." >&2
        exit 1
    fi
    echo "glass=$level $(grep '^frames=' "$report" | cut -d' ' -f1-8)"
    stop_demo
done
