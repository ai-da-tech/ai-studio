#!/bin/bash
# Run the Mac-copy debugger test against a disposable iOS simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
device=$(xcrun simctl create "Studio Flutter $$" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro "${1:-com.apple.CoreSimulator.SimRuntime.iOS-26-2}")
cleanup() {
    xcrun simctl shutdown "$device" || true
    xcrun simctl delete "$device"
}
trap cleanup EXIT
xcrun simctl bootstatus "$device" -b
unset STUDIO_FLUTTER_EMULATOR
export FLUTTER_SUPPRESS_ANALYTICS=true CI=true STUDIO_FLUTTER_APP=1 STUDIO_FLUTTER_SIMULATOR="$device"
swift test --package-path Packages/StudioKit --filter aFlutterAppOfAProjectElsewhereStopsOnTheMacFromItsCopy
