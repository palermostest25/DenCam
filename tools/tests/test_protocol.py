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
