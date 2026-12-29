# Phone with a broken screen

A phone whose display stays black can still be a camera if Android runs and USB debugging was already allowed for your
computer. `tools/headless-pixel/headless.sh` opens the phone in a window with [scrcpy](https://github.com/Genymobile/scrcpy).
You do everything in Android's normal interface; nothing is bypassed.

> **Battery first.** If the battery is bent, swollen or was damaged during a repair, do not charge or use the phone. Have
> the battery replaced. A long recording heats the phone, which makes a damaged battery more dangerous.

## Setup

Install scrcpy (`brew install scrcpy`, `winget install Genymobile.scrcpy` with Git Bash, or your Linux package manager). Then:

1. `./headless.sh install <apk>` installs or updates without touching recordings or pairing.
2. `./headless.sh open` wakes the phone and opens DenCam. Unlock it in the window, allow the permissions, join the camera Wi-Fi, finish the setup.
3. `./headless.sh pair` asks for the link from Studio. It works once, expires after five minutes and is not written to the shell history.
4. Check for a live picture in Studio, record ten seconds, and play the copied file. The phone listing its cameras proves nothing until a file plays.

Make a screen lock optional on this phone if you accept that risk, because after a restart Android needs an unlock before any app can use the camera.

## Without the laptop

Turn on **Setup > Volume keys**. While DenCam is open, hold a volume key for two seconds:

| Key | Does | The phone vibrates |
| --- | --- | --- |
| up | starts recording | once, long: real frames are being written |
| down | stops | twice, short: everything is saved |
| either | did not work | five times, short |

No vibration means DenCam did not react. Studio, if it is connected, always shows the real state.

## At a gig

1. Start the phone. Connect it to the laptop by USB once and run `./headless.sh open`. Unlock, check that it says Ready, close the window, unplug.
2. DenCam keeps the camera armed. It rejoins Studio by itself.
3. A black screen looks the same whether the camera is armed or not. **Trust only the tile in Studio**, or `./headless.sh status`.
4. If it does not come back to the Wi-Fi: USB, `./headless.sh open`, and check the Wi-Fi in the window.
5. Keep the USB cable in your bag. It is also the way to copy footage if the Wi-Fi fails: in DenCam choose **Recordings > Export to Downloads**, then `adb pull /sdcard/Download/DenCam`.
