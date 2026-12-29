#!/bin/bash
# Run the Mac-copy debugger test against a disposable iOS simulator.
set -euo pipefail
cd "$(dirname "$0")/.."
device=$(xcrun simctl create "Studio Flutter $$" com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro ${1:+"$1"})
cleanup() {
    xcrun simctl shutdown "$device" || true
    xcrun simctl delete "$device"
}
trap cleanup EXIT
xcrun simctl bootstatus "$device" -b
unset TEST_RUNNER_STUDIO_FLUTTER_EMULATOR
export TEST_RUNNER_FLUTTER_SUPPRESS_ANALYTICS=true TEST_RUNNER_CI=true
export TEST_RUNNER_STUDIO_FLUTTER_APP=1 TEST_RUNNER_STUDIO_FLUTTER_SIMULATOR="$device"
bash scripts/test-studiokit.sh \
    '-only-testing:DebuggingTests/FlutterAppDebugTests/aFlutterAppOfAProjectElsewhereStopsOnTheMacFromItsCopy()'
