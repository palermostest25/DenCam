"""End-to-end test of the Android app on an attached device or emulator, driven by the reference Studio.

Records with the real Camera2 + MediaCodec pipeline. On an emulator the sensor is synthetic; on a phone it is the real camera.

  python tools/android_e2e.py --host 10.0.2.2 [--fresh] [--seconds 25] [--segment 5]

--fresh clears the app's data first. It destroys recordings kept inside the app, so it is never the default.
"""
import argparse, asyncio, base64, json, os, pathlib, re, shutil, subprocess, sys, time, uuid

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from dencam_ref import proto  # noqa: E402
from dencam_ref.checks import look_and_lenses  # noqa: E402
from dencam_ref.studio import RefStudio, mono  # noqa: E402

PKG = "app.dencam.camera"
ADB = shutil.which("adb") or os.path.expanduser("~/android-sdk/platform-tools/adb")


def adb(*a, check=True):
    return subprocess.run([ADB, *a], check=check, capture_output=True, text=True).stdout


def inside(command):
    """Runs a shell command in the app's data folder: as root on an emulator, otherwise with run-as on a debug build."""
    script = base64.b64encode(command.encode()).decode()  # survives the quoting of adb, run-as and sh
    where = f"cd /data/data/{PKG} && sh" if adb("shell", "id", "-u").strip() == "0" else f"run-as {PKG} sh"
    return adb("shell", f"echo {script} | base64 -d > /data/local/tmp/dencam.sh && {where} < /data/local/tmp/dencam.sh", check=False)


def tap(*texts, timeout=20):
    end = time.time() + timeout
    while time.time() < end:
        xml = adb("exec-out", "uiautomator", "dump", "/dev/tty", check=False)
        for text in texts:
            m = re.search(r'text="%s"[^>]*?bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"' % re.escape(text), xml)
            if m:
                x0, y0, x1, y1 = map(int, m.groups())
                adb("shell", "input", "tap", str((x0 + x1) // 2), str((y0 + y1) // 2))
                return text
        time.sleep(0.5)
    raise TimeoutError(f"No {texts} on screen")


def ffprobe(path):
    out = json.loads(subprocess.run(["ffprobe", "-v", "error", "-show_streams", "-show_format", "-count_packets", "-of", "json", str(path)],
                                    check=True, capture_output=True, text=True).stdout)
    # Keep the file's own timestamps: dropped frames make them uneven, and a fixed rate would round two onto one.
    errors = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-fps_mode", "passthrough", "-enc_time_base", "demux", "-f", "null", "-"], capture_output=True, text=True).stderr
    return {s["codec_type"]: s for s in out["streams"]}, float(out["format"]["duration"]), errors.strip()


def step(text):
    print(f"\n== {text}", flush=True)


async def gentle_copy(studio, link, sid):
    """Copies a finished file at the lowest speed while the recording goes on."""
    clip, t0 = link.manifests[sid]["clips"][0], time.monotonic()
    path = await studio.transfer(link, sid, clip["clipId"], whileRecording=True, maxBytesPerSec=250_000)
    rate = clip["bytes"] / (time.monotonic() - t0) / 1e6
    print(f"copied {clip['bytes'] / 1e6:.2f} MB at {rate:.2f} MB/s while recording; limit 0.25")
    assert rate < 0.3 and not ffprobe(path)[2]


async def straight_to_studio(studio, link):
    """For a phone with little storage: finished files leave it during the take, and only after Studio verified them."""
    assert (await link.command("SET_DIRECT", args={"on": True}))[1]["ok"]
    await link.wait(lambda c: c.state["direct"] and c.state["segmentSeconds"] <= 15 and c.state["state"] in ("READY", "INTERRUPTED", "COMPLETE"), 20, "direct mode")
    await asyncio.sleep(1)  # the camera was opened again for the shorter files; wait for its pictures
    await link.wait(lambda c: 0 <= (c.state["preview"]["lastFrameAgeMs"] or 9999) < 1000, 30, "pictures")
    sid, ack, res = await studio.record_start(link, "Straight to Studio")
    assert res and res["ok"], (ack, res)
    moved, during, end = [], 0, time.monotonic() + 240
    while time.monotonic() < end:
        link = await fresh_link(studio)
        if len(moved) == 2 and not during:
            assert link.state["state"] == "RECORDING", link.state["state"]
            during = len(moved)
            assert (await link.command("STOP", sid))[1]["ok"]
        m = link.manifests.get(sid)
        left = [c["clipId"] for c in m["clips"]] if m else []
        if during and m["state"] == "COMPLETE" and not left:
            break
        if not left or left[0] in moved:  # the receipt is on its way
            await asyncio.sleep(0.2)
            continue
        try:
            path = await studio.transfer(link, sid, left[0], timeout=30, whileRecording=True, maxBytesPerSec=6_000_000)
        except (proto.ProtocolError, TimeoutError, OSError, AttributeError) as e:  # the recorder goes first, or a frozen test machine lost the connection
            print("asking again:", e)
            await asyncio.sleep(2)
            continue
        assert not ffprobe(path)[2]
        moved.append(left[0])
    else:
        raise AssertionError(f"files did not leave the phone: {len(moved)} moved")
    print(f"{during} files left the phone during the take, {len(moved)} in all; nothing is left on it")
    assert (await link.command("SET_DIRECT", args={"on": False}))[1]["ok"]
    return link


async def fresh_link(studio, old=None, timeout=60):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        l = next(iter(studio.links.values()), None)
        if l and l is not old and l.state and l.health and l.caps and l.offset is not None:
            return l
        await asyncio.sleep(0.1)
    raise TimeoutError("camera did not connect")


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="10.0.2.2", help="address of this machine as seen from the phone")
    p.add_argument("--fresh", action="store_true")
    p.add_argument("--root", action="store_true", help="emulators only: use adb root, needed to test the release build")
    p.add_argument("--seconds", type=float, default=25)
    p.add_argument("--segment", type=int, default=5)
    p.add_argument("--fps", type=int, default=30)
    p.add_argument("--size", default="1920x1080")
    p.add_argument("--codec", default="h264")
    p.add_argument("--out", default="/tmp/dencam-e2e")
    a = p.parse_args()
    out = pathlib.Path(a.out)
    shutil.rmtree(out, ignore_errors=True)
    studio = await RefStudio(out).start()
    if a.root:
        adb("root")
        adb("wait-for-device")
    if a.fresh:
        step("First run: permissions and onboarding through the UI")
        adb("shell", "pm", "clear", PKG)
        adb("shell", "am", "start", "-W", "-n", f"{PKG}/.MainActivity")
        for _ in range(2):
            tap("Allow")
            tap("While using the app")
            await asyncio.sleep(1)
        tap("Finish setup")
        await asyncio.sleep(3)
        adb("shell", "am", "force-stop", PKG)
        f = "shared_prefs/dencam.xml"
        inside(f"sed 's#</map>#<int name=\"segment\" value=\"{a.segment}\" /></map>#' {f} > cache/p && cat cache/p > {f}")

    step("Pairing link opens an approval dialog; owner taps Pair")
    uri = studio.new_offer([a.host])
    adb("shell", f"am start -W -a android.intent.action.VIEW -d '{uri}' {PKG}")
    await asyncio.to_thread(tap, "Pair")
    link = await fresh_link(studio)
    print("connected:", link.hello["model"], "Android", link.hello["osVersion"], "offset", round(link.offset), "ms rtt", round(min(link.samples)[0], 1))
    print("lenses:", json.dumps(link.caps["lenses"])[:600])
    w, h = map(int, a.size.split("x"))
    fmt = {"width": w, "height": h, "fps": a.fps, "codec": a.codec, "bitrate": 16_000_000, "audio": True}
    ack, res = await link.command("SET_FORMAT", args=fmt)
    print("format:", ack, res and res["ok"])
    if not ack["accepted"]:
        fmt.update(width=1280, height=720)
        ack, _ = await link.command("SET_FORMAT", args=fmt)
        print("fallback 720p:", ack)
        assert ack["accepted"]
    await link.wait_state("READY")
    ack, res = await link.command("PREPARE", args={"plannedMinutes": 1})
    print("preflight:", json.dumps(res["data"]))

    step("Preview")
    n = len(link.previews)
    await link.wait(lambda c: len(c.previews) >= n + 5 or len(c.previews) == 20, 15, "previews")
    _, m, jpg = link.previews[-1]
    (out / "preview.jpg").parent.mkdir(exist_ok=True)
    (out / "preview.jpg").write_bytes(jpg)
    print("preview", m["width"], "x", m["height"], len(jpg), "bytes, rotation", m["rotation"])

    step("Scheduled start, idempotent retry")
    sid, cid = str(uuid.uuid4()), str(uuid.uuid4())
    at = int(mono() + link.offset + 2000)
    args = {"sessionName": "E2E", "startAtMonoMs": at}
    ack, res = await link.command("START_AT", sid, args, cid=cid)
    assert ack["accepted"] and res["ok"], (ack, res)
    print("first frame", res["data"]["firstSampleMonoMs"] - at, "ms after the deadline")
    assert (await link.command("START_AT", sid, args, cid=cid)) == (ack, res)
    begun = mono()
    await link.wait(lambda c: c.state["state"] == "RECORDING" and c.state["recording"]["samples"] > 30, 10, "samples")
    assert (await link.command("STOP", str(uuid.uuid4())))[0]["code"] == "WRONG_SESSION"

    step("Studio vanishes for 6 s while recording")
    studio.server.close()
    studio.drop_all()
    await asyncio.sleep(6)
    studio.server = await asyncio.start_server(studio._serve, "0.0.0.0", studio.port, ssl=studio.identity.ctx, limit=2**20)
    link = await fresh_link(studio, link)
    s = link.state
    print("after outage:", s["state"], s["recording"]["elapsedMs"], "ms,", s["recording"]["segments"], "segments, dropped", s["recording"]["dropped"])
    assert s["state"] == "RECORDING" and s["sessionId"] == sid
    await asyncio.sleep(max(0, a.seconds - (mono() - begun) / 1000))
    stop_at = link.state
    ack, res = await link.command("STOP", sid)
    assert ack["accepted"] and res["ok"], (ack, res)
    await link.wait_state("COMPLETE", "READY")
    clips = link.manifests[sid]["clips"]
    print(len(clips), "clips, dropped", stop_at["recording"]["dropped"], "flags", stop_at["flags"])

    step("Verified transfer and media checks")
    total = 0
    for c in clips:
        t0 = time.monotonic()
        path = await studio.transfer(link, sid, c["clipId"])
        rate = c["bytes"] * 8 / (time.monotonic() - t0) / 1e6
        streams, duration, errors = ffprobe(path)
        v = streams["video"]
        total += int(v["nb_read_packets"])
        print(f"{c['file']} {c['bytes']/1e6:.1f} MB {rate:.0f} Mb/s | {v['codec_name']} {v['width']}x{v['height']} frames={v['nb_read_packets']} (manifest {c['frames']}) "
              f"dur={duration:.3f}s manifest={c['durationMs']}ms gap={c['gapBeforeUs']}us audio={'audio' in streams} decode_errors={errors or 'none'}")
        assert int(v["nb_read_packets"]) == c["frames"] and not errors
        assert abs(float(v["duration"]) * 1000 - c["durationMs"]) < 40, f"the picture lasts {v['duration']} s"
    seqs = [c["seq"] for c in clips]
    assert seqs == list(range(1, len(clips) + 1))
    for x, y in zip(clips, clips[1:]):
        assert abs(x["startPtsUs"] + x["durationMs"] * 1000 - y["startPtsUs"]) < 2000, "segments must be contiguous"
    print("frames in files:", total, "reported by recorder at stop:", stop_at["recording"]["samples"])

    step("File length, sync cue, live picture and copying during a recording")
    await link.wait_state("READY")
    await look_and_lenses(link)
    assert (await link.command("SET_SEGMENT", args={"seconds": 5}))[0]["accepted"] is False
    assert (await link.command("SET_SEGMENT", args={"seconds": 15}))[1]["ok"]
    await link.wait(lambda c: c.state["segmentSeconds"] == 15 and c.state["state"] == "READY", 15, "15 s files")
    await link.command("PREVIEW_MODE", args={"mode": "live"})
    sid3, ack, res = await studio.record_start(link, "Gentle")
    assert res and res["ok"], (ack, res)
    at = int(mono() + link.offset + 2500)
    cue = asyncio.create_task(link.command("SYNC_CUE", args={"atMonoMs": at, "sound": True}))
    await asyncio.sleep(1.2)
    (out / "cue-countdown.png").write_bytes(subprocess.run([ADB, "exec-out", "screencap", "-p"], capture_output=True).stdout)
    ack, res = await cue
    print("flash", res["data"]["flashMonoMs"] - at, "ms from target")
    assert res["ok"] and abs(res["data"]["flashMonoMs"] - at) < 150
    m, jpg = link.previews[-1][1:]
    first, last = link.previews[0][0], link.previews[-1][0]
    print("live picture", m["width"], "x", m["height"], round((len(link.previews) - 1) * 1000 / (last - first), 1), "per second")
    await link.wait(lambda c: sid3 in c.manifests and c.manifests[sid3]["clips"], 40, "first file of the running take")
    clip = link.manifests[sid3]["clips"][0]
    plain, _ = await link.command("TRANSFER", sid3, {"clipId": clip["clipId"]})
    assert plain["code"] == "RECORDING", plain
    if link.state["transfers"]["held"]:  # a slow emulator drops frames; then the phone must refuse
        ack, _ = await link.command("TRANSFER", sid3, {"clipId": clip["clipId"], "whileRecording": True})
        print("phone put the recorder first:", ack)
        assert ack["code"] == "RECORDER_PRIORITY"
    else:
        await gentle_copy(studio, link, sid3)
    assert link.state["state"] == "RECORDING"
    assert (await link.command("STOP", sid3))[1]["ok"]
    await link.command("PREVIEW_MODE", args={"mode": "grid"})
    assert (await link.command("DIAGNOSTICS"))[1]["data"]["lines"]

    step("Process killed mid-recording")
    await link.wait_state("READY")
    sid2, ack, res = await studio.record_start(link, "Killed")
    assert res and res["ok"], (ack, res)
    await link.wait(lambda c: sid2 in c.manifests and len(c.manifests[sid2]["clips"]) >= 2, 90, "two finished files")
    await asyncio.sleep(3)
    inside(f"kill -9 $(pidof {PKG})")
    await asyncio.sleep(1)
    if a.fresh:
        inside("sed 's#</map>#<long name=\"calmMs\" value=\"0\" /></map>#' shared_prefs/dencam.xml > cache/p && cat cache/p > shared_prefs/dencam.xml")
    adb("shell", "am", "start", "-W", "-n", f"{PKG}/.MainActivity")
    link = await fresh_link(studio, link)
    await link.wait(lambda c: sid2 in c.manifests, 10, "manifest")
    m = link.manifests[sid2]
    print("after relaunch:", m["state"], len(m["clips"]), "clips,", [(c["file"], c["reason"]) for c in m["corrupt"]], "camera state", link.state["state"])
    assert m["state"] == "INTERRUPTED" and len(m["clips"]) >= 2 and len(m["corrupt"]) == 1
    assert link.state["state"] not in ("RECORDING", "START_PENDING"), "must not resume by itself"
    path = await studio.transfer(link, sid2, m["clips"][0]["clipId"])
    assert not ffprobe(path)[2]
    refused = await link.command("DELETE_VERIFIED", sid2, {"clipIds": [m["clips"][1]["clipId"]]})
    assert refused[1]["code"] == "NOT_VERIFIED"
    if a.fresh:
        step("Copying during a recording")
        await link.wait_state("READY", "INTERRUPTED")
        sid4, ack, res = await studio.record_start(link, "Copy")
        assert res and res["ok"], (ack, res)
        await link.wait(lambda c: sid4 in c.manifests and c.manifests[sid4]["clips"], 60, "first file of the running take")
        await gentle_copy(studio, link, sid4)
        assert link.state["state"] == "RECORDING"
        assert (await link.command("STOP", sid4))[1]["ok"]
        step("Straight to Studio: a phone with little storage")
        await link.wait_state("READY", "INTERRUPTED", "COMPLETE")
        await straight_to_studio(studio, link)
    print("\nPASS")


if __name__ == "__main__":
    asyncio.run(main())
