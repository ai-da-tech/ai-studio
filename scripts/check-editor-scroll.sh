#!/bin/bash
# Time Accessibility round trips in two large files. The helper targets only the demo process.
set -euo pipefail
cd "$(dirname "$0")/.."
binary="${STUDIO_BUILD_DIR:-build-check}/Build/Products/Debug/AIStudioCode.app/Contents/MacOS/AIStudioCode"
[[ -x "$binary" ]] || { echo "Build AIStudioCode Debug first." >&2; exit 2; }
temp=$(mktemp -d)
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    rm -rf "$temp"
}
trap cleanup EXIT
mkdir "$temp/demo"
for file in First Second; do
    awk 'BEGIN{for(i=0;i<7500;i++) print "let value" i " = " i " + 42"}' >"$temp/demo/$file.swift"
done
cat >"$temp/check.swift" <<'SWIFT'
import AppKit
import ApplicationServices

let app = AXUIElementCreateApplication(Int32(CommandLine.arguments[1])!)
func value(_ element: AXUIElement, _ key: String) -> AnyObject? {
    var result: CFTypeRef?
    AXUIElementCopyAttributeValue(element, key as CFString, &result)
    return result
}
func collect(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 17 else { return [] }
    let children = value(element, "AXChildren") as? [AXUIElement] ?? []
    return [element] + children.flatMap { collect($0, depth: depth + 1) }
}
guard AXIsProcessTrusted() else { print("Accessibility access required"); exit(2) }
var texts: [AXUIElement] = []
var bars: [AXUIElement] = []
for _ in 0..<30 {
    sleep(1)
    let views = (value(app, "AXWindows") as? [AXUIElement] ?? []).flatMap { collect($0) }
    texts = views.filter {
        value($0, "AXRole") as? String == "AXTextArea" && (value($0, "AXNumberOfCharacters") as? Int ?? 0) > 100000
    }
    bars = views.filter {
        value($0, "AXOrientation") as? String == "AXVerticalOrientation" && value($0, "AXRole") as? String == "AXScrollBar"
    }
    if texts.count == 2 && bars.count >= 2 { break }
}
guard texts.count == 2, bars.count >= 2 else { print("Split editor unavailable"); exit(2) }
sleep(2)
var elapsed: [Double] = []
var matches = 0
var failures = 0
for index in 0..<240 {
    let bar = bars[index % 2]
    let target = Double(index * 17 % 101) / 100
    let start = ProcessInfo.processInfo.systemUptime
    if AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: target)) != .success { failures += 1 }
    if let actual = value(bar, "AXValue") as? Double, abs(actual - target) < 0.02 { matches += 1 }
    if index % 10 == 0 {
        var range = CFRange(location: index * 173 % 120000, length: 5)
        let selection = AXValueCreate(.cfRange, &range)!
        if AXUIElementSetAttributeValue(texts[index / 10 % 2], "AXSelectedTextRange" as CFString, selection) != .success {
            failures += 1
        }
    }
    elapsed.append(1000 * (ProcessInfo.processInfo.systemUptime - start))
    usleep(65000)
}
elapsed.sort()
print("matches", matches, "failures", failures, "median_ms", elapsed[120], "p95_ms", elapsed[227], "worst_ms", elapsed[239])
if failures > 0 || matches != elapsed.count { exit(1) }
SWIFT
swiftc "$temp/check.swift" -o "$temp/check"
"$binary" -ApplePersistenceIgnoreState YES -StudioDemo YES -StudioDemoFolder "$temp/demo" \
    -StudioOpenFile First.swift -StudioSplit right -StudioSplitFile Second.swift >"$temp/log" 2>&1 &
pid=$!
"$temp/check" "$pid"
