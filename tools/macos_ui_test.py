"""Runs the macOS Studio UI test with simulated phones and collects its screenshots.

The test clicks "Copy link"; this script hands every new link to the simulator, as a phone's scanner would.
"""
import json, os, pathlib, shutil, subprocess, sys, tempfile, threading, time, uuid

app, out = pathlib.Path(sys.argv[1]).resolve(), pathlib.Path(sys.argv[2])
root = pathlib.Path(__file__).resolve().parent.parent
work = pathlib.Path(tempfile.mkdtemp())
subprocess.run(["pbcopy"], input=b"")
sim = subprocess.Popen([sys.executable, "-u", root / "tools/dencam_ref/simulator.py", "--stdin", "--segment", "4", "--clip-bytes", "20000000", "--data", work / "phones"], stdin=subprocess.PIPE, text=True)


def feed():
    seen = ""
    while sim.poll() is None:
        link = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
        if link.startswith("dencam://pair") and link != seen:
            seen = link
            sim.stdin.write(f"pair {link}\n")
            sim.stdin.flush()
        time.sleep(0.3)


threading.Thread(target=feed, daemon=True).start()
env = dict(os.environ, TEST_RUNNER_DENCAM_APP=str(app), TEST_RUNNER_DENCAM_PROFILE="uitest-" + uuid.uuid4().hex[:6])
result = work / "result.xcresult"
code = subprocess.run(["xcodebuild", "test", "-quiet", "-project", root / "apps/macos-studio/DenCamStudio.xcodeproj", "-scheme", "UITests", "-destination", "platform=macOS",
                       "-derivedDataPath", root / "build/dd-macos-ui", "-resultBundlePath", result], env=env).returncode
sim.kill()
out.mkdir(parents=True, exist_ok=True)
raw = work / "attachments"
subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", result, "--output-path", raw])
if (raw / "manifest.json").exists():
    for test in json.loads((raw / "manifest.json").read_text()):
        for a in test["attachments"]:
            shutil.copy(raw / a["exportedFileName"], out / a["suggestedHumanReadableName"].replace(" ", "_"))
sys.exit(code)
