"""Taps through the parts of the Android app that android_e2e.py does not reach: pairing by hand, local recording,
stand mode and export. Run it after android_e2e.py on the same emulator or phone.

  python tools/android_ui_test.py --host 10.0.2.2 --out ui-test-android
"""
import argparse, asyncio, json, pathlib, re, subprocess, sys, tempfile, time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from android_e2e import ADB, PKG, adb, fresh_link, tap  # noqa: E402
from dencam_ref import proto  # noqa: E402
from dencam_ref.studio import RefStudio  # noqa: E402


def screen():
    return adb("exec-out", "uiautomator", "dump", "/dev/tty", check=False)


def see(pattern, timeout=20):
    end = time.time() + timeout
    while time.time() < end:
        if m := re.search(pattern, screen()):
            return m
        time.sleep(0.4)
    raise TimeoutError(f"Not on screen: {pattern}")


def tab(name):
    """The navigation bar comes last on screen; a panel can have the same word as its title."""
    see(f'text="{name}"', 60)
    x0, y0, x1, y1 = map(int, re.findall(r'text="%s"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"' % name, screen())[-1])
    adb("shell", "input", "tap", str((x0 + x1) // 2), str((y0 + y1) // 2))


def fields():
    return [tuple(map(int, m)) for m in re.findall(r'class="android.widget.EditText"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', screen())]


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="10.0.2.2")
    p.add_argument("--out", default="ui-test-android")
    a = p.parse_args()
    out = pathlib.Path(a.out)
    out.mkdir(parents=True, exist_ok=True)

    def shot(name):
        time.sleep(0.7)
        (out / f"{name}.png").write_bytes(subprocess.run([ADB, "exec-out", "screencap", "-p"], capture_output=True).stdout)

    studio = await RefStudio(tempfile.mkdtemp()).start()
    do = asyncio.to_thread
    adb("shell", "am", "start", "-W", "-n", f"{PKG}/.MainActivity")

    print("== Pairing by hand: the ID is compared before the code is sent")
    studio.new_offer([a.host])
    await do(tab, "Setup")
    await do(shot, "1-setup")
    await do(tap, "Enter by hand")
    await do(see, "Pair by hand")
    for i, text in enumerate([f"{a.host}:{studio.port}", studio.offer["code"].lower()]):
        for _ in range(3):  # the first keys can be lost or doubled while the keyboard opens for the first time
            x0, y0, x1, y1 = (await do(fields))[i - 2]  # read again: the keyboard moves the dialog
            adb("shell", "input", "tap", str((x0 + x1) // 2), str((y0 + y1) // 2))
            await asyncio.sleep(1.5)
            adb("shell", "input", "keyevent", "KEYCODE_MOVE_END", *["KEYCODE_DEL"] * 40)
            adb("shell", "input", "text", text)
            await asyncio.sleep(1)
            if f'text="{text}"' in await do(screen):
                break
        else:
            raise AssertionError(f"could not type {text}")
    await do(tap, "Continue")
    short = "-".join(re.findall("....", studio.identity.fingerprint[:16].upper()))
    await do(see, short)
    assert studio.offer, "the code must not be sent before the owner confirmed the ID"
    await do(shot, "2-compare")
    await do(tap, "It matches, pair")
    link = await fresh_link(studio)
    print("connected; ID on the phone:", short)

    print("== Local recording in stand mode, stopped by holding the screen")
    await do(tab, "Camera")
    await do(see, '"Ready"|"Saved"')
    await do(shot, "3-home")
    await do(tap, "Record here")
    await link.wait_state("RECORDING")
    await do(shot, "4-recording")
    await do(tap, "Dim for the stand")
    await do(see, "Stand mode. Recording")
    await do(shot, "5-stand")
    adb("shell", "input", "tap", "360", "700")
    await asyncio.sleep(2)
    assert link.state["state"] == "RECORDING", "a short touch must not stop the recording"
    adb("shell", "input", "swipe", "360", "700", "360", "700", "2600")
    await link.wait_state("COMPLETE", "READY")
    print("short touch ignored, two-second hold stopped it")
    adb("shell", "input", "keyevent", "KEYCODE_BACK")

    print("== Volume keys: off by default, then a two-second hold starts and stops")
    await do(tab, "Setup")
    for _ in range(6):
        if "Volume keys" in await do(screen):
            break
        adb("shell", "input", "swipe", "360", "1100", "360", "500", "300")
    xml = await do(screen)
    y0, y1 = map(int, re.search(r'text="Volume keys"[^>]*?bounds="\[\d+,(\d+)\]\[\d+,(\d+)\]"', xml).groups())
    adb("shell", "input", "tap", "640", str(y1 + 55))
    await do(shot, "5a-volume-setting")
    key = lambda name: adb("shell", "input", "keyevent", "--duration", "2600", name)  # noqa: E731
    await link.wait_state("READY")
    await do(key, "KEYCODE_VOLUME_UP")
    await link.wait_state("RECORDING")
    await asyncio.sleep(3)
    await do(key, "KEYCODE_VOLUME_DOWN")
    await link.wait_state("COMPLETE")
    print("started and stopped without the screen")

    print("== Export with manifest")
    await do(tab, "Recordings")
    await do(tap, "Export to Downloads")
    await do(see, "Exported to Download/DenCam/Local-recording", 40)
    await do(shot, "6-export")
    files = adb("shell", "find /sdcard/Download/DenCam -type f").split()
    manifest = json.loads(adb("shell", "cat", next(f for f in files if f.endswith("manifest.json") and "Local-recording" in f)))
    folder = next(f for f in files if f.endswith("manifest.json") and "Local-recording" in f).rsplit("/", 1)[0]
    for c in manifest["clips"]:
        got = adb("shell", "sha256sum", f"{folder}/{c['file']}").split()[0]
        assert got == c["sha256"], c["file"]
    proto.validate(manifest)
    print(len(manifest["clips"]), "exported files match the manifest")
    print("\nPASS")


asyncio.run(main())
