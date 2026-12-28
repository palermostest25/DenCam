"""Copies screenshots, recordings and the final view hierarchy out of an Xcode test result."""
import json, pathlib, re, shutil, subprocess, tempfile


def collect(result, out):
    raw, out = pathlib.Path(tempfile.mkdtemp()), pathlib.Path(out)
    out.mkdir(parents=True, exist_ok=True)
    subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--path", result, "--output-path", raw], stdout=subprocess.DEVNULL)
    if not (raw / "manifest.json").exists():
        return
    for test in json.loads((raw / "manifest.json").read_text()):
        for a in test["attachments"]:
            name = re.sub(r"_\d+_[0-9A-F-]{36}", "", a["suggestedHumanReadableName"])
            if name.endswith((".png", ".mp4")) or name.startswith("App UI hierarchy"):
                shutil.copy(raw / a["exportedFileName"], out / re.sub(r"[^A-Za-z0-9.-]+", "-", name))
