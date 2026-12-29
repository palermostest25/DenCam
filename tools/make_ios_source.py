"""Writes the app source that Feather and AltStore read, so an iPhone can fetch new versions of the unsigned app.

  python tools/make_ios_source.py dist/DenCam-1.1.0-ios-unsigned.ipa > ios-source.json
"""
import datetime, json, pathlib, plistlib, re, sys, zipfile

ipa = pathlib.Path(sys.argv[1])
repo = "https://github.com/palermostest25/DenCam"
with zipfile.ZipFile(ipa) as z:
    info = plistlib.loads(z.read(next(n for n in z.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n))))
version = info["CFBundleShortVersionString"]
about = "Turns an iPhone into a fixed camera for DJ sets. Records locally and is controlled by DenCam Studio on a Mac or Windows laptop."
json.dump({
    "name": "DenCam", "identifier": "app.dencam.source", "sourceURL": f"{repo}/releases/latest/download/ios-source.json", "website": repo,
    "apps": [{
        "name": info["CFBundleDisplayName"], "bundleIdentifier": info["CFBundleIdentifier"], "developerName": "DenCam", "subtitle": "Remote camera for DJ sets",
        "localizedDescription": about, "tintColor": "FF453A", "iconURL": "https://raw.githubusercontent.com/palermostest25/DenCam/main/apps/ios-camera/Resources/Assets.xcassets/AppIcon.appiconset/icon.png",
        "versions": [{
            "version": version, "date": datetime.date.today().isoformat(), "size": ipa.stat().st_size, "minOSVersion": info["MinimumOSVersion"],
            "downloadURL": f"{repo}/releases/download/v{version}/{ipa.name}", "localizedDescription": f"See {repo}/releases/tag/v{version}",
        }],
        "appPermissions": {"entitlements": [], "privacy": {k: v for k, v in info.items() if k.endswith("UsageDescription")}},
    }],
    "news": [],
}, sys.stdout, indent=2, ensure_ascii=False)
