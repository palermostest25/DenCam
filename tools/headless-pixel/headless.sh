#!/bin/bash
# Assisted setup for a phone whose screen does not work. You see and touch the phone through scrcpy; every permission
# is still granted by you in Android's own dialogs. Needs adb and scrcpy, and USB debugging already authorised.
#
#   ./headless.sh install DenCam-1.0.0-android.apk   install or update, keeping recordings and pairing
#   ./headless.sh open                               unlock through the mirror, then open DenCam
#   ./headless.sh pair                               paste Studio's pairing link; it is not stored anywhere
#   ./headless.sh status                             is DenCam on screen, charging, connected to Wi-Fi?
#
# With several phones attached: ANDROID_SERIAL=<serial> ./headless.sh ...   (adb devices)
set -euo pipefail
pkg=app.dencam.camera
shows() { local pattern=$1; shift; grep -q "$pattern" <<< "$(adb shell "$@" | tr -d '\r')"; }
need() { command -v "$1" > /dev/null || { echo "Install $1 first: https://github.com/Genymobile/scrcpy (it includes adb)" >&2; exit 1; }; }
need adb
state=$(adb get-state 2>/dev/null || true)
[ "$state" = device ] || { echo "No authorised phone found. Connect one phone with USB debugging allowed for this computer." >&2; exit 1; }

battery() {
  local d; d=$(adb shell dumpsys battery | tr -d '\r')
  echo "Battery $(awk '/^  level/{print $2}' <<< "$d") %, $(awk '/^  temperature/{printf "%.1f", $2/10}' <<< "$d") °C, powered: $(awk '/powered: true/{print $1; f=1} END{if(!f)print "no"}' <<< "$d" | paste -sd, -)"
}
mirror() { need scrcpy; echo "Opening the phone's screen. Close the window when you are done; the camera keeps running."; scrcpy --no-audio --stay-awake --window-title "DenCam phone" "$@"; }
warn() { echo "Do not charge or use this phone if its battery is bent or swollen. Have it replaced first."; }

case "${1:-}" in
  install) [ -f "${2:-}" ] || { echo "Usage: $0 install <file.apk>" >&2; exit 1; }
    warn; adb install -r "$2"; echo "Installed. Next: $0 open" ;;
  open) warn; battery
    adb shell input keyevent KEYCODE_WAKEUP
    ( sleep 4; adb shell am start -n "$pkg/.MainActivity" > /dev/null ) &
    echo "Unlock the phone in the mirror. In DenCam: allow the permissions, finish setup, check that it says Ready."
    mirror ;;
  pair) # Read without echo, so the one-time code reaches neither the shell history nor the terminal.
    read -rsp "In Studio choose Add camera, then Copy link. Paste it here and press Enter: " link; echo
    [[ $link =~ ^dencam://pair\?[A-Za-z0-9=\&.,:%_~-]+$ ]] || { echo "That is not a DenCam pairing link." >&2; exit 1; }
    printf "am start -a android.intent.action.VIEW -d '%s' %s\n" "$link" "$pkg" | adb shell > /dev/null
    unset link
    echo "Compare the Studio ID in the mirror with the one in Studio, then tap Pair."; mirror ;;
  status) battery
    shows "ResumedActivity.*$pkg" dumpsys activity activities && echo "DenCam is on screen" || echo "DenCam is NOT on screen: run $0 open"
    shows "isForeground=true" dumpsys activity services "$pkg" && echo "The camera is armed" || echo "The camera is NOT armed"
    adb shell cmd wifi status 2>/dev/null | tr -d '\r' | grep -m1 -oE 'Wifi is connected to .*|Wifi is (disabled|not connected).*' || echo "Wi-Fi state unknown" ;;
  *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
