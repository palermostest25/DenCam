"""Checks shared by the end-to-end tests of both phone apps."""
import asyncio

from . import proto


async def look_and_lenses(link):
    """Every camera control the phone says it has, set from Studio and reported back."""
    c = link.caps["controls"]
    proto.validate(link.caps)
    for lens in link.caps["lenses"]:
        print("lens", lens["id"], lens["name"], f'{lens["factor"] * lens["minZoom"]:.1f}x to {lens["factor"] * lens["maxZoom"]:.1f}x', "joined" if lens["combined"] else "")

    async def put(action, args, key, value):
        ack, res = await link.command(action, args=args)
        assert res and res["ok"], (action, ack, res)
        await link.wait(lambda s: s.state["controls"][key] == value, 6, f"{action} {args} -> {key} {value}")
        print(action, args, "ok")
    if c["isoMax"] > 0:
        await put("SET_EXPOSURE", {"mode": "manual", "iso": int(c["isoMin"]) * 2, "shutterUs": 20_000}, "exposure", "manual")
        print("camera reports ISO", link.state["controls"]["iso"], "shutter", link.state["controls"]["shutterUs"])
        await put("SET_EXPOSURE", {"mode": "auto"}, "exposure", "auto")
    if c["manualFocus"]:
        await put("SET_FOCUS", {"mode": "manual", "distance": 0.5}, "focus", "manual")
        await put("SET_FOCUS", {"mode": "auto"}, "focus", "auto")
    if "locked" in c["whiteBalance"]:
        await put("SET_WHITE_BALANCE", {"mode": "locked"}, "whiteBalance", "locked")
        await put("SET_WHITE_BALANCE", {"mode": "auto"}, "whiteBalance", "auto")
    if c["torch"]:
        await put("SET_TORCH", {"on": True}, "torch", True)
        await put("SET_TORCH", {"on": False}, "torch", False)
    if c["stabilisation"]:
        await put("SET_STABILISATION", {"on": True}, "stabilised", True)
        await put("SET_STABILISATION", {"on": False}, "stabilised", False)
    await link.wait_state("READY")
    for mode, quality in (("grid", "auto"), ("focus", "auto"), ("grid", "saver"), ("grid", "auto")):
        assert (await link.command("PREVIEW_MODE", args={"mode": mode, "quality": quality}))[1]["ok"]
        await asyncio.sleep(4)
        first, last = link.previews[0], link.previews[-1]
        print("preview", mode, quality, last[1]["width"], "wide,", round((len(link.previews) - 1) * 1000 / (last[0] - first[0]), 1), "per second; allowed", link.state["preview"])
