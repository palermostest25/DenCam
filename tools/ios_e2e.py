"""End-to-end test of the iOS app in the Simulator, driven by the reference Studio.

  python tools/ios_e2e.py --out ui-test-ios [--device "iPhone 17"]

The Simulator has no camera, so frames are synthetic. This proves the app, recorder, storage and protocol; it proves
nothing about a real iPhone's sensor, heat, battery or Wi-Fi. Use docs/physical-device-test-plan.md for that.
"""
import argparse, asyncio, json, os, pathlib, subprocess, sys, tempfile, time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from dencam_ref.studio import RefStudio, mono  # noqa: E402
from android_e2e import ffprobe, fresh_link, step  # noqa: E402
from xcresult import collect  # noqa: E402

ROOT, APP = pathlib.Path(__file__).resolve().parent.parent, "app.dencam.camera"


def simctl(*a, check=True):
    return subprocess.run(["xcrun", "simctl", *a], check=check, capture_output=True, text=True).stdout


async def check_media(studio, link, sid):
    clips, total = link.manifests[sid]["clips"], 0
    for c in clips:
        streams, duration, errors = ffprobe(await studio.transfer(link, sid, c["clipId"]))
        v = streams["video"]
        total += int(v["nb_read_packets"])
        print(f"{c['file']} {c['bytes']/1e6:.1f} MB {v['codec_name']} {v['width']}x{v['height']} frames={v['nb_read_packets']} (manifest {c['frames']}) dur={duration:.3f}s gap={c['gapBeforeUs']}us audio={'audio' in streams} errors={errors or 'none'}")
        assert int(v["nb_read_packets"]) == c["frames"] and not errors
    assert [c["seq"] for c in clips] == list(range(1, len(clips) + 1))
    for x, y in zip(clips, clips[1:]):
        assert abs(x["startPtsUs"] + x["durationMs"] * 1000 - y["startPtsUs"]) < 2000, "segments must be contiguous"
    return total


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--device", default="iPhone 17")
    p.add_argument("--out", default="ui-test-ios")
    a = p.parse_args()
    work, out = pathlib.Path(tempfile.mkdtemp()), pathlib.Path(a.out)
    devices = [d for r in json.loads(simctl("list", "devices", "available", "-j"))["devices"].values() for d in r if d["name"] == a.device]
    udid = devices[-1]["udid"]
    simctl("boot", udid, check=False)
    simctl("bootstatus", udid, "-b")
    simctl("status_bar", udid, "override", "--time", "9:41", "--batteryState", "charged", "--batteryLevel", "100", check=False)
    studio = await RefStudio(work / "studio").start()
    result = work / "result.xcresult"
    uri = studio.new_offer(["127.0.0.1"])
    studio.offer["until"] += 900_000  # building and booting take longer than a pairing code normally lives
    env = dict(os.environ, TEST_RUNNER_DENCAM_LINK=uri)
    test = await asyncio.create_subprocess_exec("xcodebuild", "test", "-quiet", "-project", str(ROOT / "apps/ios-camera/DenCam.xcodeproj"), "-scheme", "DenCam", "-destination", f"id={udid}",
                                                "-derivedDataPath", str(ROOT / "build/dd-ios-sim"), "-resultBundlePath", str(result), "-parallel-testing-enabled", "NO", env=env)
    try:
        step("The UI test sets the app up and approves the pairing link")
        joined = asyncio.create_task(fresh_link(studio, timeout=900))
        ended = asyncio.create_task(test.wait())
        await asyncio.wait({joined, ended}, return_when=asyncio.FIRST_COMPLETED)
        assert joined.done(), "the UI test ended before the camera connected"
        link = joined.result()
        print("connected:", link.hello["model"], "iOS", link.hello["osVersion"], "simulated:", link.hello.get("simulated"))
        step("Scheduled start, Studio outage, stop, verified copies")
        await link.wait_state("READY")
        sid, ack, res = await studio.record_start(link, "Simulator set", 2000)
        assert ack["accepted"] and res["ok"], (ack, res)
        await asyncio.sleep(8)
        studio.server.close()
        studio.drop_all()
        await asyncio.sleep(4)
        studio.server = await asyncio.start_server(studio._serve, "0.0.0.0", studio.port, ssl=studio.identity.ctx, limit=2**20)
        link = await fresh_link(studio, link)
        assert link.state["state"] == "RECORDING" and link.state["sessionId"] == sid, link.state
        await asyncio.sleep(14)
        ack, res = await link.command("STOP", sid)
        assert ack["accepted"] and res["ok"], (ack, res)
        await link.wait_state("COMPLETE", "READY")
        print("frames copied:", await check_media(studio, link, sid))
        code = await test.wait()
        assert code == 0, f"UI test failed with {code}"
    finally:
        if test.returncode is None:
            test.kill()
            await test.wait()
        collect(result, out)

    async def relaunch(old):
        simctl("launch", "--terminate-running-process", udid, APP, "-segment", "4")
        l = await fresh_link(studio, old)
        await l.wait_state("READY", "INTERRUPTED")
        return l

    step("File length, sync cue, live picture and copying during a recording")
    link = await relaunch(link)
    assert (await link.command("SET_SEGMENT", args={"seconds": 5}))[0]["accepted"] is False
    assert (await link.command("SET_SEGMENT", args={"seconds": 15}))[1]["ok"]
    await link.wait(lambda c: c.state["segmentSeconds"] == 15 and c.state["state"] == "READY", 15, "15 s files")
    await link.command("PREVIEW_MODE", args={"mode": "live"})
    sid, ack, res = await studio.record_start(link, "Gentle")
    assert res and res["ok"], (ack, res)
    at = int(mono() + link.offset + 9000)  # a screenshot takes seconds
    cue = asyncio.create_task(link.command("SYNC_CUE", args={"atMonoMs": at, "sound": True}))
    await asyncio.sleep(1.2)
    simctl("io", udid, "screenshot", str(out / "12-cue.png"))
    ack, res = await cue
    assert res["ok"], (ack, res)
    print("flash", res["data"]["flashMonoMs"] - at, "ms from target; live picture", link.previews[-1][1]["width"], "x", link.previews[-1][1]["height"],
          round((len(link.previews) - 1) * 1000 / (link.previews[-1][0] - link.previews[0][0]), 1), "per second")
    assert abs(res["data"]["flashMonoMs"] - at) < 150
    await link.wait(lambda c: sid in c.manifests and c.manifests[sid]["clips"], 40, "first file of the running take")
    clip = link.manifests[sid]["clips"][0]
    assert (await link.command("TRANSFER", sid, {"clipId": clip["clipId"]}))[0]["code"] == "RECORDING"
    if link.state["transfers"]["held"]:
        print("held:", link.state["transfers"]["held"])
        assert (await link.command("TRANSFER", sid, {"clipId": clip["clipId"], "whileRecording": True}))[0]["code"] == "RECORDER_PRIORITY"
        await link.command("PREVIEW_MODE", args={"mode": "off"})
        await link.wait(lambda c: c.state["transfers"]["held"] is None, 150, "a minute without dropped frames")
    t0 = time.monotonic()
    await studio.transfer(link, sid, clip["clipId"], whileRecording=True, maxBytesPerSec=1_000_000)
    print(f"copied {clip['bytes'] / 1e6:.1f} MB at {clip['bytes'] / (time.monotonic() - t0) / 1e6:.1f} MB/s while recording; limit 1.0")
    assert link.state["state"] == "RECORDING"
    assert (await link.command("STOP", sid))[1]["ok"]
    assert (await link.command("DIAGNOSTICS"))[1]["data"]["lines"]
    await check_media(studio, link, sid)

    step("App killed while recording")
    link = await relaunch(link)
    sid, ack, res = await studio.record_start(link, "Killed")
    assert res and res["ok"], (ack, res)
    await asyncio.sleep(10)
    link = await relaunch(link)
    await link.wait(lambda c: sid in c.manifests, 10, "manifest")
    m = link.manifests[sid]
    print(m["state"], len(m["clips"]), "clips,", m["corrupt"])
    assert m["state"] == "INTERRUPTED" and len(m["clips"]) >= 2 and link.state["state"] != "RECORDING"
    await check_media(studio, link, sid)

    step("Another app comes to the front while recording")
    sid, ack, res = await studio.record_start(link, "Left the screen")
    assert res and res["ok"], (ack, res)
    await asyncio.sleep(6)
    simctl("launch", udid, "com.apple.mobilesafari")
    await asyncio.sleep(8)
    simctl("io", udid, "screenshot", str(out / "11-other-app.png"))
    simctl("launch", udid, APP)  # the owner comes back to DenCam, which iOS kept in memory
    await asyncio.sleep(6)
    data = pathlib.Path(simctl("get_app_container", udid, APP, "data").strip())
    print("phone log:", *(data / "Library/Application Support/dencam.log").read_text().splitlines()[-12:], sep="\n  ")
    link = await fresh_link(studio, link)
    await link.wait_state("INTERRUPTED")  # it never resumes by itself
    await link.wait(lambda c: sid in c.manifests, 10, "manifest")
    m = link.manifests[sid]
    print(m["state"], len(m["clips"]), "clips,", m["corrupt"])
    assert m["state"] == "INTERRUPTED" and len(m["clips"]) >= 2 and not m["corrupt"], "everything recorded up to the switch must be saved"
    await check_media(studio, link, sid)
    print("\nPASS")


if __name__ == "__main__":
    asyncio.run(main())
