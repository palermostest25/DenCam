#!/bin/bash
# Creates a throwaway emulator, installs the given APK (default: debug build) and runs the end-to-end test on it.
set -euo pipefail
cd "$(dirname "$0")/.."
apk=${1:-apps/android-camera/app/build/outputs/apk/debug/app-debug.apk}
sdk=${ANDROID_HOME:-$HOME/android-sdk} image="system-images;android-35;google_apis;x86_64"
export PATH="$sdk/cmdline-tools/latest/bin:$sdk/emulator:$sdk/platform-tools:$PATH" ANDROID_SERIAL=emulator-5580
# avdmanager and emulator disagree about the default folder when XDG_CONFIG_HOME is set, so name it.
export ANDROID_AVD_HOME=$(mktemp -d)
yes | sdkmanager --install emulator platform-tools "$image" > /dev/null || true
echo no | avdmanager create avd -n dencam -k "$image" --force > /dev/null
sed -i 's/^hw.camera.back.*/hw.camera.back=emulated/; s/^hw.ramSize.*/hw.ramSize=4096/' "$ANDROID_AVD_HOME/dencam.avd/config.ini"
emulator -avd dencam -port 5580 -no-window -no-audio -no-snapshot -no-boot-anim -gpu swiftshader > /tmp/dencam-emulator.log 2>&1 &
emulator=$!
trap 'kill $emulator 2>/dev/null; rm -rf "$ANDROID_AVD_HOME"' EXIT
timeout 120 adb wait-for-device || { cat /tmp/dencam-emulator.log; exit 1; }
timeout 300 bash -c 'until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d "\r")" = 1 ]; do sleep 2; done' || { tail -50 /tmp/dencam-emulator.log; exit 1; }
adb shell "wm size 720x1520; wm density 280; settings put global hide_error_dialogs 1; for a in window_animation_scale transition_animation_scale animator_duration_scale; do settings put global \$a 0; done"
adb install -r "$apk"
python3 -u tools/android_e2e.py --fresh --root --size 1280x720 "${@:2}"
python3 -u tools/android_ui_test.py --out "${UI_OUT:-ui-test-android}"
