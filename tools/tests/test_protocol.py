import asyncio, base64, json, os, uuid
import pytest
from dencam_ref import proto
from dencam_ref.simulator import SimCamera
from dencam_ref.studio import RefStudio

VEC = proto.ROOT / "protocol/conformance"


def load(name):
    return json.loads((VEC / name).read_text())


def test_vectors():
    for v in load("frames.json"):
        assert proto.encode_frame(v["header"], bytes.fromhex(v["bodyHex"])).hex() == v["frameHex"]
    for v in load("sanitise.json"):
        assert proto.sanitise(v["input"]) == v["output"], v
    p = load("pairing.json")
    for v in p["valid"]:
        got = proto.parse_pair_uri(v["uri"])
        assert all(got[k] == v[k] for k in got)
    for uri in p["invalid"]:
        with pytest.raises(proto.ProtocolError):
            proto.parse_pair_uri(uri)
    for v in p["codes"]:
        assert proto.normalise_code(v["input"]) == v["output"]
    h = load("handshake.json")
    assert proto.verify_hello(h, h["nonce"], h["fingerprint"])
    assert not proto.verify_hello({**h, "channel": h["wrongChannel"]}, h["nonce"], h["fingerprint"])
    assert not proto.verify_hello(h, h["nonce"], "00" * 32)


def test_schema_covers_examples():
    for f in (proto.ROOT / "protocol/examples").glob("*.json"):
        proto.validate(json.loads(f.read_text()))


class Rig:
    def __init__(self, tmp, **kw):
        self.tmp, self.kw = tmp, kw

    async def __aenter__(self):
        self.studio = await RefStudio(self.tmp / "ssd", host="127.0.0.1").start()
        self.cam = SimCamera(self.tmp / "phone", segment=0.5, clip_bytes=9_000_000, **self.kw)
        await self.cam.pair(self.studio.new_offer(["127.0.0.1"]))
        self.task = asyncio.create_task(self.cam.run())
        await self.link()
        return self

    async def link(self, old=None):
        while (l := self.studio.links.get(self.cam.identity.device_id)) is None or l is old or not l.state or not l.health or l.offset is None:
            await asyncio.sleep(0.02)
        return l

    async def __aexit__(self, *a):
        self.task.cancel()
        await self.studio.stop()


def test_record_outage_transfer(tmp_path):
    async def go():
        async with Rig(tmp_path, faults=["drop-transfer", "corrupt-chunk"]) as r:
            link = await r.link()
            cid, sid = str(uuid.uuid4()), str(uuid.uuid4())
            start = {"sessionName": "T", "startAtMonoMs": r.cam.mono() + 200}
            a1, r1 = await link.command("START_AT", sid, start, cid=cid)
            assert a1["accepted"] and r1["ok"]
            a2, r2 = await link.command("START_AT", sid, start, cid=cid)      # retry of the same command
            assert (a2, r2) == (a1, r1)
            other, _ = await link.command("START_AT", str(uuid.uuid4()), start)
            assert other["code"] == "SESSION_ACTIVE"
            wrong, _ = await link.command("STOP", str(uuid.uuid4()))
            assert wrong["code"] == "WRONG_SESSION"
            await r.cam.go_offline(1)
            link = await asyncio.wait_for(r.link(link), 20)
            assert link.state["state"] == "RECORDING" and link.state["recording"]["elapsedMs"] > 900
            ack, res = await link.command("STOP", sid)
            assert ack["accepted"] and res["ok"]
            await link.wait_state("COMPLETE")
            clips = link.manifests[sid]["clips"]
            assert [c["seq"] for c in clips] == list(range(1, len(clips) + 1))
            again, _ = await link.command("START_AT", sid, start)
            assert again["code"] == "SESSION_CLOSED"
            for c in clips:
                for attempt in range(4):
                    try:
                        out = await r.studio.transfer(link, sid, c["clipId"], timeout=3)
                        break
                    except asyncio.TimeoutError:
                        pass
                assert proto.sha256_hex(out.read_bytes()) == c["sha256"]
            assert any(max(v) > 0 for v in r.studio.verified["resumed_from"].values())
            await asyncio.sleep(0.2)
            assert len(r.cam.receipts) == len(clips)
    asyncio.run(go())


def test_security(tmp_path):
    async def go():
        async with Rig(tmp_path) as r:
            uri = r.studio.new_offer(["127.0.0.1"])
            await SimCamera(tmp_path / "b", 2).pair(uri)
            with pytest.raises(proto.ProtocolError, match="PAIRING_REJECTED"):   # single use
                await SimCamera(tmp_path / "c", 3).pair(uri)
            stranger = SimCamera(tmp_path / "d", 4)
            stranger.studio = proto.parse_pair_uri(uri)
            for ch in ("control", "preview", "transfer"):
                with pytest.raises(proto.ProtocolError, match="NOT_PAIRED"):
                    await stranger._open(ch)
            with pytest.raises(proto.ProtocolError, match="fingerprint"):
                await proto.dial("127.0.0.1", r.studio.port, "00" * 32)
            # captured HELLO replayed on a new connection
            fp = r.studio.identity.fingerprint
            c = await proto.dial("127.0.0.1", r.studio.port, fp)
            ch, _ = await c.recv()
            info = dict(name="x", platform="simulator", model="x", osVersion="0", appVersion="0")
            hello = r.cam.identity.hello("control", ch, fp, **info)
            c.close()
            c = await proto.dial("127.0.0.1", r.studio.port, fp)
            await c.recv()
            await c.send(hello)
            assert (await c.recv())[0]["code"] == "BAD_SIGNATURE"
    asyncio.run(go())


def test_minor_version_1_functions(tmp_path):
    async def go():
        async with Rig(tmp_path) as r:
            link = await r.link()
            assert {"cue", "copy-while-recording", "segment-length"} <= set(link.caps["features"])
            assert (await link.command("SET_SEGMENT", args={"seconds": 5}))[0]["code"] == "BAD_REQUEST"
            assert (await link.command("SET_SEGMENT", args={"seconds": 30}))[1]["ok"]
            await link.wait(lambda l: l.state["segmentSeconds"] == 30, 5)
            sid, _, res = await r.studio.record_start(link, "Copy", 100)
            assert res["ok"]
            at = r.cam.mono() + 300
            _, cue = await link.command("SYNC_CUE", sid, {"atMonoMs": at, "sound": True})
            assert 0 <= cue["data"]["flashMonoMs"] - at < 100
            await link.wait(lambda l: l.manifests.get(sid, {}).get("clips") or l.state["recording"]["segments"], 5)
            await link.command("LIST_CLIPS")
            clip = link.manifests[sid]["clips"][0]["clipId"]
            assert (await link.command("TRANSFER", sid, {"clipId": clip}))[0]["code"] == "RECORDING"
            r.cam.faults.add("hot")
            asked = {"clipId": clip, "whileRecording": True, "maxBytesPerSec": 20_000_000}
            await asyncio.sleep(1)
            assert (await link.command("TRANSFER", sid, asked))[0]["code"] == "RECORDER_PRIORITY"
            await link.wait(lambda l: l.state["transfers"]["held"], 5)
            r.cam.faults.discard("hot")
            r.studio.requested[clip] = asyncio.get_running_loop().create_future()
            assert (await link.command("TRANSFER", sid, asked))[0]["accepted"]
            out = await asyncio.wait_for(r.studio.requested[clip], 20)
            assert out.stat().st_size == link.manifests[sid]["clips"][0]["bytes"] and link.state["state"] == "RECORDING"
            assert (await link.command("STOP", sid))[1]["ok"]
    asyncio.run(go())


def test_direct_phone_deletes_only_what_was_verified(tmp_path):
    async def go():
        async with Rig(tmp_path, faults=["lose-receipt"]) as r:
            link = await r.link()
            assert "direct" in link.caps["features"] and link.state["direct"] is False
            assert (await link.command("SET_DIRECT", args={"on": True}))[1]["ok"]
            await link.wait(lambda l: l.state["direct"] and l.state["segmentSeconds"] == 15, 5)
            sid, _, res = await r.studio.record_start(link, "Direct", 100)
            assert res["ok"]
            await link.wait(lambda l: l.manifests.get(sid, {}).get("clips"), 5)
            await asyncio.sleep(1)
            clip = link.manifests[sid]["clips"][0]
            for lost in (True, False):
                await r.studio.transfer(link, sid, clip["clipId"], whileRecording=True, maxBytesPerSec=50_000_000)
                await asyncio.sleep(0.3)
                (r.studio.dest / f"000001-{clip['clipId'][:8]}.mp4").rename(r.studio.dest / f"{clip['clipId']}.part")
                assert (r.cam.dir / sid / clip["file"]).exists() is lost  # no receipt, no deletion
                assert any(c["clipId"] == clip["clipId"] for c in link.manifests[sid]["clips"]) is lost
            assert (await link.command("TRANSFER", sid, {"clipId": clip["clipId"], "whileRecording": True}))[0]["code"] == "UNKNOWN_CLIP"
            assert (await link.command("STOP", sid))[1]["ok"]
    asyncio.run(go())


def test_camera_controls_and_preview_quality(tmp_path):
    async def go():
        async with Rig(tmp_path) as r:
            link = await r.link()
            assert {"manual-camera", "preview-quality"} <= set(link.caps["features"])
            assert (await link.command("PREVIEW_MODE", args={"mode": "focus", "quality": "saver"}))[1]["ok"]
            await link.wait(lambda l: l.state["preview"]["fps"] == 12 and l.state["preview"]["quality"] == "saver", 5)
            for action, args in (("SET_EXPOSURE", {"mode": "manual", "iso": 800, "shutterUs": 20_000}), ("SET_FOCUS", {"mode": "manual", "distance": 0.8}),
                                 ("SET_WHITE_BALANCE", {"mode": "manual", "temperature": 4300}), ("SET_TORCH", {"on": True}), ("SET_CAMERA", {"lensId": "1"})):
                assert (await link.command(action, args=args))[1]["ok"], action
            await link.wait(lambda l: l.state["lensId"] == "1", 5)
            c = link.state["controls"]
            assert (c["iso"], c["shutterUs"], c["focusDistance"], c["temperature"], c["torch"]) == (800, 20_000, 0.8, 4300, True)
            proto.validate(link.state)
            proto.validate(link.caps)
            sid, _, res = await r.studio.record_start(link, "Lens", 100)
            assert res["ok"]
            assert (await link.command("SET_CAMERA", args={"lensId": "0"}))[0]["code"] == "RECORDING"
            assert (await link.command("SET_STABILISATION", args={"on": True}))[0]["code"] == "RECORDING"
            assert (await link.command("SET_CAMERA", args={"zoom": 1.5}))[1]["ok"]  # zoom works during a recording
            assert (await link.command("STOP", sid))[1]["ok"]
    asyncio.run(go())
