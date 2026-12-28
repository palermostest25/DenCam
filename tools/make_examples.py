"""Writes protocol/examples/*.json: one real message of each kind, captured from the simulator talking to the reference Studio."""
import asyncio, json, pathlib, sys, tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from dencam_ref import proto  # noqa: E402
from dencam_ref.simulator import SimCamera  # noqa: E402
from dencam_ref.studio import RefStudio  # noqa: E402

OUT, seen = proto.ROOT / "protocol/examples", {}
send = proto.Conn.send


async def spy(self, header, body=b""):
    name = header["type"] + ("-" + header["action"] if header["type"] == "COMMAND" else "")
    if name not in seen or header["type"] in ("STATE", "MANIFEST"):  # later ones are richer
        seen[name] = json.loads(json.dumps(header))
    await send(self, header, body)


async def main():
    proto.Conn.send = spy
    tmp = pathlib.Path(tempfile.mkdtemp())
    studio = await RefStudio(tmp / "ssd", host="127.0.0.1").start()
    cam = SimCamera(tmp / "phone", segment=0.5, clip_bytes=9_000_000)
    await cam.pair(studio.new_offer(["127.0.0.1"]))
    task = asyncio.create_task(cam.run())
    while not (link := studio.links.get(cam.identity.device_id)) or not link.state or link.offset is None:
        await asyncio.sleep(0.05)
    await link.command("PREPARE", args={"plannedMinutes": 90})
    session, _, _ = await studio.record_start(link, "Perth DJ Hub", 300)
    await asyncio.sleep(1.6)
    recording = dict(seen["STATE"])
    await link.command("STOP", session)
    await link.wait_state("COMPLETE", "READY")
    await studio.transfer(link, session, link.manifests[session]["clips"][0]["clipId"])
    task.cancel()
    seen["STATE"] = recording
    OUT.mkdir(exist_ok=True)
    for old in OUT.glob("*.json"):
        old.unlink()
    for name, message in seen.items():
        proto.validate(message)
        (OUT / f"{name.lower()}.json").write_text(json.dumps(message, indent=2, ensure_ascii=False) + "\n")
    print(len(seen), "examples:", ", ".join(sorted(seen)))


asyncio.run(main())
