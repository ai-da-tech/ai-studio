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
mode=${1:-}
set -- -avd StudioTest
if [[ $mode == --webcam ]]; then set -- "$@" -camera-back webcam0; fi
"$sdk/emulator/emulator" "$@" -no-snapshot -no-window -no-audio -no-boot-anim -port "$port" >"$ANDROID_AVD_HOME/log" 2>&1 &
pid=$!
for ((i=0;i<120;i++)); do
    if ! kill -0 "$pid"; then tail "$ANDROID_AVD_HOME/log"; exit 1; fi
    if [[ $("$adb" -s "$id" shell getprop sys.boot_completed 2>/dev/null) == 1 ]]; then
        if [[ $mode == --webcam ]]; then
            device() { perl -e 'alarm 20; exec @ARGV' "$adb" -s "$id" "$@"; }
            for ((attempt=0;attempt<30;attempt++)); do
                if device shell cmd package resolve-activity --brief -a android.media.action.STILL_IMAGE_CAMERA |
                    grep -q '^com.android.camera2/'; then break; fi
                sleep 1
            done
            device shell am start -W -a android.media.action.STILL_IMAGE_CAMERA | grep 'Status: ok'
            sleep 3
            # The stock Camera2 app closes its probe session while asking about geotags.
            layout=$(device exec-out uiautomator dump /dev/tty | tr '<' '\n')
            control() { grep -F "resource-id=\"com.android.camera2:id/$1\"" <<<"$layout"; }
            tapControl() {
                local node
                node=$(control "$1")
                [[ $node =~ bounds=\"\[([0-9]+),([0-9]+)\]\[([0-9]+),([0-9]+)\] ]] || return 1
                device shell input tap "$(((BASH_REMATCH[1]+BASH_REMATCH[3])/2))" "$(((BASH_REMATCH[2]+BASH_REMATCH[4])/2))"
            }
            if control check_box >/dev/null && control confirm_button >/dev/null; then
                if control check_box | grep -q 'checked="true"'; then tapControl check_box; fi
                tapControl confirm_button
            fi
            frames() {
                device shell dumpsys media.camera | awk '/Frames produced:/ { total += $3 } END { print total+0 }'
            }
            first=0
            for ((sample=0;sample<10;sample++)); do
                sleep 3
                first=$(frames)
                if (( first > 0 )); then break; fi
            done
            sleep 8
            last=$(frames)
            echo "Camera frames produced: $first -> $last"
            (( first > 0 && last > first )) || exit 1
            exit 0
        fi
        unset TEST_RUNNER_STUDIO_FLUTTER_SIMULATOR
        export TEST_RUNNER_FLUTTER_SUPPRESS_ANALYTICS=true TEST_RUNNER_CI=true
        export TEST_RUNNER_STUDIO_FLUTTER_APP=1 TEST_RUNNER_STUDIO_FLUTTER_EMULATOR="$id"
        export TEST_RUNNER_ANDROID_HOME="$sdk" TEST_RUNNER_JAVA_HOME="$JAVA_HOME"
        bash scripts/test-studiokit.sh \
            '-only-testing:DebuggingTests/FlutterAppDebugTests/aFlutterAppOfAProjectElsewhereStopsOnTheMacFromItsCopy()'
        exit 0
    fi
    sleep 1
done
exit 1
