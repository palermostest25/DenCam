"""Draws the DenCam mark for every platform. Needs Pillow. Output is committed; run only when the mark changes."""
import json, pathlib
from PIL import Image, ImageDraw

ROOT = pathlib.Path(__file__).resolve().parents[1]
INK, TEXT, REC = (12, 14, 17, 255), (242, 244, 247, 255), (255, 67, 56, 255)


def mark(size, rounded, scale=1.0):
    s = size * 4
    img = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    pad = int(s * 0.09) if rounded else 0
    if rounded:
        d.rounded_rectangle((pad, pad, s - pad, s - pad), radius=int((s - 2 * pad) * 0.225), fill=INK)
    else:
        d.rectangle((0, 0, s, s), fill=INK)
    c, r, arm, w = s / 2, s * 0.25 * scale, s * 0.12 * scale, int(s * 0.05 * scale)
    for sx in (-1, 1):
        for sy in (-1, 1):
            x, y = c + sx * r, c + sy * r
            d.line([(x - sx * arm, y), (x, y), (x, y - sy * arm)], fill=TEXT, width=w, joint="curve")
            for p in ((x - sx * arm, y), (x, y - sy * arm)):
                d.ellipse((p[0] - w / 2, p[1] - w / 2, p[0] + w / 2, p[1] + w / 2), fill=TEXT)
    q = s * 0.115 * scale
    d.ellipse((c - q, c - q, c + q, c + q), fill=REC)
    return img.resize((size, size), Image.LANCZOS)


ico = ROOT / "apps/windows-studio/src/DenCam.Studio/Assets/DenCam.ico"
ico.parent.mkdir(parents=True, exist_ok=True)
mark(256, True, 1.15).save(ico, sizes=[(n, n) for n in (16, 24, 32, 48, 64, 128, 256)])
ios = ROOT / "apps/ios-camera/Resources/Assets.xcassets"
(ios / "AppIcon.appiconset").mkdir(parents=True, exist_ok=True)
info = {"author": "xcode", "version": 1}
(ios / "Contents.json").write_text(json.dumps({"info": info}))
mark(1024, False, 1.1).convert("RGB").save(ios / "AppIcon.appiconset/icon.png")
(ios / "AppIcon.appiconset/Contents.json").write_text(json.dumps({"images": [{"filename": "icon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}], "info": info}))
mac = ROOT / "apps/macos-studio/Resources/Assets.xcassets"
(mac / "AppIcon.appiconset").mkdir(parents=True, exist_ok=True)
(mac / "Contents.json").write_text(json.dumps({"info": info}))
images = []
for pt in (16, 32, 128, 256, 512):
    for k in (1, 2):
        mark(pt * k, True, 1.1).save(mac / f"AppIcon.appiconset/{pt}@{k}x.png")
        images.append({"filename": f"{pt}@{k}x.png", "idiom": "mac", "scale": f"{k}x", "size": f"{pt}x{pt}"})
(mac / "AppIcon.appiconset/Contents.json").write_text(json.dumps({"images": images, "info": info}))
