#!/bin/bash
# Keep the emulator's writable data separate from the user's devices.
set -euo pipefail
cd "$(dirname "$0")/.."
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home}"
export ANDROID_HOME="$sdk" FLUTTER_SUPPRESS_ANALYTICS=true CI=true
ANDROID_AVD_HOME="$(mktemp -d)"
export ANDROID_AVD_HOME
port=5580
id=emulator-$port
adb="$sdk/platform-tools/adb"
if "$adb" devices | grep -q "^$id[[:space:]]"; then
    rmdir "$ANDROID_AVD_HOME"
    exit 2
fi
cleanup() {
    if [[ -n ${pid:-} ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" || true
    fi
    rm -rf "$ANDROID_AVD_HOME"
}
trap cleanup EXIT
echo no | "$sdk/cmdline-tools/latest/bin/avdmanager" create avd -n StudioTest -k 'system-images;android-36.1;google_apis_playstore;arm64-v8a'
"$sdk/emulator/emulator" -avd StudioTest -no-snapshot -no-window -no-audio -no-boot-anim -port "$port" >"$ANDROID_AVD_HOME/log" 2>&1 &
pid=$!
for ((i=0;i<120;i++)); do
    if ! kill -0 "$pid"; then tail "$ANDROID_AVD_HOME/log"; exit 1; fi
    if [[ $("$adb" -s "$id" shell getprop sys.boot_completed 2>/dev/null) == 1 ]]; then
        unset STUDIO_FLUTTER_SIMULATOR
        export STUDIO_FLUTTER_APP=1 STUDIO_FLUTTER_EMULATOR="$id"
        swift test --package-path Packages/StudioKit --filter aFlutterAppOfAProjectElsewhereStopsOnTheMacFromItsCopy
        exit 0
    fi
    sleep 1
done
exit 1
