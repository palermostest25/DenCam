"""Simulated DenCam cameras for development and CI.

Always announces itself with simulated=true and platform "simulator"; Studio labels it.
Passing tests against this proves the protocol and Studio, never a physical camera.

  python -m dencam_ref.simulator --uri 'dencam://pair?...' --count 4 --data /tmp/sim
"""
import argparse, asyncio, json, os, pathlib, random, shutil, struct, sys, time, uuid

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from dencam_ref import proto  # noqa: E402

FIX = pathlib.Path(__file__).resolve().parents[1] / "fixtures"
START = time.monotonic()
ACTIVE = ("START_PENDING", "RECORDING", "STOP_PENDING", "FINALISING")


class Refused(Exception):
    def __init__(self, code, message):
        self.code, self.message = code, message


class SimCamera:
    def __init__(self, data, index=1, segment=3.0, clip_bytes=600_000, faults=(), skew_ms=None, battery=87, model=None):
        self.dir = pathlib.Path(data) / f"cam{index}"
        self.identity = proto.DeviceIdentity.load(self.dir / "key.pem")
        self.name, self.model = f"Sim {index}", model or f"Simulator {index}"
        self.skew = random.Random(index).randint(10**5, 10**8) if skew_ms is None else skew_ms
        self.segment, self.clip_bytes, self.faults = segment, clip_bytes, set(faults)
        self.sessions_file = self.dir / "sessions.json"
        self.sessions = json.loads(self.sessions_file.read_text()) if self.sessions_file.exists() else {}
        for s in self.sessions.values():
            if s["state"] in ACTIVE:
                s["state"] = "INTERRUPTED"
        rf = self.dir / "receipts.json"
        self.receipts = set(json.loads(rf.read_text())) if rf.exists() else set()
        gf = self.dir / "gone.json"
        self.gone = set(json.loads(gf.read_text())) if gf.exists() else set()  # deleted from this phone after a verified copy
        self.direct = False
        self.state, self.session, self.rec, self.error = "READY", None, None, None
        self.format = {"width": 1920, "height": 1080, "fps": 30, "codec": "h264", "bitrate": 16_000_000, "audio": True}
        self.mode, self.flags, self.seq, self.battery = "grid", ["SIMULATED"], 0, battery
        self.answers, self.control, self.studio, self.uploads = {}, None, None, {}
        self.rec_task, self.last_preview, self.segment_seconds, self.cues = None, None, 60, []
        self.quality, self.lens, self.zoom, self.torch, self.stabilised = "auto", "0", 1.0, False, False
        self.look = {"exposure": "auto", "ev": 0, "iso": 400, "shutterUs": 10_000, "focus": "auto", "focusDistance": 0.5, "whiteBalance": "auto", "temperature": None}
        self.online = asyncio.Event()
        self.online.set()

    def mono(self):
        return int((time.monotonic() - START) * 1000) + self.skew

    # ---- connection management -------------------------------------------------
    async def pair(self, uri):
        self.studio = proto.parse_pair_uri(uri)
        await self._open("control", {"token": self.studio["token"]}, enrol=True)
        (self.dir / "studio.json").write_text(json.dumps(self.studio))

    def load_pairing(self):
        self.studio = json.loads((self.dir / "studio.json").read_text())

    async def _open(self, channel, pairing=None, enrol=False):
        s, conn, last = self.studio, None, None
        for host in s["hosts"]:
            try:
                conn = await proto.dial(host, s["port"], s["fingerprint"])
                break
            except (OSError, asyncio.TimeoutError) as e:
                last = e
        if not conn:
            raise last
        challenge, _ = await conn.recv()
        extra = {"pairing": pairing} if pairing else {}
        await conn.send(self.identity.hello(channel, challenge, s["fingerprint"], name=self.name, platform="simulator",
                                            model=self.model, osVersion="0", appVersion="1.0.0", simulated=True, **extra))
        reply, _ = await conn.recv()
        if reply["type"] != "WELCOME":
            conn.close()
            raise proto.ProtocolError(f"{reply.get('code')}: {reply.get('message')}")
        conn.limits = proto.POST_AUTH
        if enrol:
            conn.close()
        return conn

    async def run(self):
        delay = 0.5
        while True:
            await self.online.wait()
            try:
                self.control = await self._open("control")
                delay = 0.5
                await self._control_loop()
            except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError) as e:
                print(f"[{self.name}] disconnected: {type(e).__name__}", flush=True)
            except proto.ProtocolError as e:
                print(f"[{self.name}] refused: {e}", flush=True)
                if "NOT_PAIRED" in str(e) or "REVOKED" in str(e):
                    return
            self.control = None
            await asyncio.sleep(delay * random.uniform(0.8, 1.2))
            delay = min(delay * 2, 15)

    async def go_offline(self, seconds):
        """Simulated Wi-Fi loss: sockets die, the recorder does not notice."""
        self.online.clear()
        if self.control:
            self.control.w.transport.abort()
        for c in list(self.uploads.values()):
            if hasattr(c, "w"):
                c.w.transport.abort()
        await asyncio.sleep(seconds)
        self.online.set()

    async def _control_loop(self):
        c = self.control
        await c.send(self.capabilities())
        await self.push_state()
        await c.send(self.health())
        await self.push_manifests()

        async def ticker():
            n = 0
            while True:
                await asyncio.sleep(1)
                n += 1
                await self.push_state()
                if n % 2 == 0:
                    await c.send(self.health())
        tasks = [asyncio.create_task(ticker()), asyncio.create_task(self._preview_loop())]
        try:
            while True:
                m, _ = await asyncio.wait_for(c.recv(), 15)
                if m["type"] == "PING":
                    if "mute" not in self.faults:
                        await c.send({"type": "PONG", "id": m["id"], "monoMs": self.mono()})
                elif m["type"] == "COMMAND":
                    asyncio.create_task(self._command(m))
        finally:
            for t in tasks:
                t.cancel()
            c.close()

    async def _send(self, m):
        if self.control:
            try:
                await self.control.send(m)
            except (OSError, AttributeError):
                pass

    async def _preview_loop(self):
        while True:
            try:
                conn, n = await self._open("preview"), 0
                try:
                    while True:
                        if self.mode != "off" and "freeze-preview" not in self.faults:
                            n += 1
                            body = (FIX / f"preview{(n % 12) + 1:02d}.jpg").read_bytes()
                            self.last_preview = self.mono()
                            await conn.send({"type": "PREVIEW", "seq": n, "monoMs": self.mono(), "width": 640,
                                             "height": 360, "rotation": 0}, body)
                            await conn.recv()
                        await asyncio.sleep(1 / max(1, self.preview()[0]))
                finally:
                    conn.close()
            except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError, proto.ProtocolError):
                await asyncio.sleep(1)

    # ---- reports ----------------------------------------------------------------
    def preview(self):
        """Pictures per second and width, as in the table of the protocol."""
        return {"off": {"auto": (0, 0)}, "grid": {"auto": (15, 640), "smooth": (30, 960), "saver": (5, 480)},
                "focus": {"auto": (30, 960), "smooth": (30, 1280), "saver": (12, 640)},
                "live": {"auto": (30, 1280), "saver": (15, 960)}}[self.mode].get(self.quality, (30, 1280) if self.mode == "live" else (0, 0))

    def capabilities(self):
        return {"type": "CAPABILITIES", "microphone": True,
                "features": ["cue", "copy-while-recording", "segment-length", "live-preview", "diagnostics", "direct", "manual-camera", "preview-quality"], "limitations": ["Simulated camera: no real footage"],
                "lenses": [{"id": "0", "name": "Simulated wide", "facing": "back", "minZoom": 1.0, "maxZoom": 8.0, "factor": 1, "combined": False, "formats": [
                    {"width": 1920, "height": 1080, "fps": [30, 60], "codecs": ["h264", "hevc"]},
                    {"width": 3840, "height": 2160, "fps": [30, 60], "codecs": ["hevc"], "dynamicRanges": ["sdr", "hlg"]}]},
                           {"id": "1", "name": "Simulated ultra wide", "facing": "back", "minZoom": 1.0, "maxZoom": 2.0, "factor": 0.5, "combined": False,
                            "formats": [{"width": 1920, "height": 1080, "fps": [30, 60], "codecs": ["h264", "hevc"]}]}],
                "controls": {"focusPoint": True, "focusLock": True, "exposureLock": True, "evMin": -2.0, "evMax": 2.0,
                             "whiteBalance": ["auto", "daylight", "incandescent", "locked"], "isoMin": 50, "isoMax": 3200, "shutterMinUs": 50, "shutterMaxUs": 33_333,
                             "temperatureMin": 2500, "temperatureMax": 8000, "manualFocus": True, "torch": True, "stabilisation": True}}

    def state_msg(self):
        self.seq += 1
        r, now = self.rec, self.mono()
        rec = None
        if r:
            sampled = r["last"]
            rec = {"firstSampleMonoMs": r["first"], "requestedStartMonoMs": r["requested"],
                   "elapsedMs": (sampled - r["first"]) if r["first"] else 0, "samples": r["samples"], "dropped": 0,
                   "lastSampleAgeMs": now - sampled if sampled else None, "segments": len(self.sessions[self.session]["clips"]),
                   "bytes": sum(c["bytes"] for c in self.sessions[self.session]["clips"])}
        waiting = [c for s in self.sessions.values() for c in s["clips"] if c["clipId"] not in self.receipts]
        return {"type": "STATE", "seq": self.seq, "monoMs": now, "state": self.state, "armed": self.state != "NOT_ARMED",
                "visible": True, "sessionId": self.session, "sessionName": self.sessions[self.session]["sessionName"] if self.session else None,
                "format": self.format, "recording": rec,
                "preview": {"mode": self.mode, "quality": self.quality, "fps": self.preview()[0], "width": self.preview()[1], "limited": None, "lastFrameAgeMs": now - self.last_preview if self.last_preview else None},
                "transfers": {"active": len(self.uploads), "unverifiedClips": len(waiting), "unverifiedBytes": sum(c["bytes"] for c in waiting),
                              "held": self.hold()},
                "flags": self.flags, "error": self.error, "lensId": self.lens, "zoom": self.zoom, "controls": self.look | {"torch": self.torch, "stabilised": self.stabilised}, "rotation": 0, "segmentSeconds": min(15, self.segment_seconds) if self.direct else self.segment_seconds,
                "direct": self.direct}

    def hold(self):
        """Why copying during this recording has to wait, or None."""
        if self.state not in ACTIVE:
            return None
        if self.state != "RECORDING" or self.mono() - self.rec["first"] < 1000:  # 10 s on real phones
            return "The recording is just starting or ending"
        return "The phone is hot" if "hot" in self.faults and not self.direct else None

    def health(self):
        free = shutil.disk_usage(self.dir).free
        rate = self.format["bitrate"] // 8 if self.state == "RECORDING" else None
        return {"type": "HEALTH", "monoMs": self.mono(), "battery": {"percent": self.battery, "charging": False},
                "storage": {"freeBytes": free, "totalBytes": shutil.disk_usage(self.dir).total, "reserveBytes": 2_000_000_000},
                "thermal": "serious" if "hot" in self.faults else "nominal", "writeBytesPerSec": rate,
                "estimatedMinutesRemaining": free // rate // 60 if rate else None, "visible": True,
                "permissions": {"camera": True, "microphone": True, "notifications": True, "localNetwork": None},
                "network": {"kind": "wifi", "rssi": -52}}

    async def push_state(self):
        await self._send(self.state_msg())

    async def push_manifests(self):
        for sid, s in self.sessions.items():
            await self._send({"type": "MANIFEST", "sessionId": sid, "studioId": self.studio["fingerprint"][:32], "corrupt": [], **s,
                              "clips": [c for c in s["clips"] if c["clipId"] not in self.gone]})

    async def remove(self, ids):
        for sid, s in self.sessions.items():
            for c in s["clips"]:
                if c["clipId"] in ids and c["clipId"] in self.receipts and c["clipId"] not in self.gone:
                    self.gone.add(c["clipId"])
                    (self.dir / sid / c["file"]).unlink(missing_ok=True)
        self.save()
        await self.push_manifests()

    def save(self):
        self.sessions_file.write_text(json.dumps(self.sessions))
        (self.dir / "gone.json").write_text(json.dumps(sorted(self.gone)))
        (self.dir / "receipts.json").write_text(json.dumps(sorted(self.receipts)))

    # ---- commands ----------------------------------------------------------------
    async def _command(self, m):
        cid = m["id"]
        if cid in self.answers:
            for a in self.answers[cid]:
                await self._send(a)
            return
        log = self.answers[cid] = []

        async def reply(t, **k):
            log.append({"type": t, "commandId": cid, **k})
            await self._send(log[-1])
        try:
            if m.get("expiresAtMonoMs") and self.mono() > m["expiresAtMonoMs"]:
                raise Refused("EXPIRED", "Command arrived too late")
            work = self._accept(m)
        except Refused as e:
            return await reply("ACK", accepted=False, code=e.code, message=e.message)
        await reply("ACK", accepted=True)
        try:
            data = await work if work else None
            await reply("RESULT", ok=True, data=data)
        except Refused as e:
            await reply("RESULT", ok=False, code=e.code, message=e.message)

    def _accept(self, m):
        a, args, sid = m["action"], m["args"], m.get("sessionId")
        busy = self.state in ACTIVE
        if a == "START_AT":
            if busy:
                if sid == self.session:
                    return None
                raise Refused("SESSION_ACTIVE", "Another session is recording")
            if sid in self.sessions:
                raise Refused("SESSION_CLOSED", "This session already ended")
            if self.state == "NOT_ARMED":
                raise Refused("NOT_ARMED", "Camera is not armed")
            return self._start(sid, args)
        if a == "STOP":
            if busy and sid != self.session:
                raise Refused("WRONG_SESSION", "That session is not the active one")
            if not busy and sid not in self.sessions:
                raise Refused("WRONG_SESSION", "Unknown session")
            if busy:
                return self._stop()
            if self.sessions[sid]["state"] != "COMPLETE":
                async def unclean():
                    raise Refused("INTERRUPTED", "The recording did not complete cleanly")
                return unclean()
            return None
        if a in ("SET_FORMAT", "SET_SEGMENT", "SET_ORIENTATION", "SET_STABILISATION", "ARM", "DISARM") and busy:
            raise Refused("RECORDING", "Not possible while recording")
        if a == "SET_FORMAT":
            self.format = args
        elif a == "SET_SEGMENT":
            if not 15 <= args["seconds"] <= 300:
                raise Refused("BAD_REQUEST", "15 to 300 seconds")
            self.segment_seconds = args["seconds"]
        elif a == "SET_CAMERA":
            lens = next((x for x in self.capabilities()["lenses"] if x["id"] == args.get("lensId", self.lens)), None)
            if not lens:
                raise Refused("UNSUPPORTED", "No such lens")
            if busy and lens["id"] != self.lens:
                raise Refused("RECORDING", "Not possible while recording")
            self.zoom = min(max(args.get("zoom", 1.0 if lens["id"] != self.lens else self.zoom), lens["minZoom"]), lens["maxZoom"])
            self.lens = lens["id"]
        elif a == "SET_EXPOSURE":
            self.look |= {"exposure": args["mode"]} | {k: args[k] for k in ("ev", "iso", "shutterUs") if k in args}
        elif a == "SET_FOCUS":
            self.look |= {"focus": args["mode"], "focusDistance": args.get("distance", self.look["focusDistance"])}
        elif a == "SET_WHITE_BALANCE":
            self.look |= {"whiteBalance": args["mode"], "temperature": args.get("temperature") if args["mode"] == "manual" else None}
        elif a == "SET_TORCH":
            self.torch = args["on"]
        elif a == "SET_STABILISATION":
            self.stabilised = args["on"]
        elif a == "SET_DIRECT":
            self.direct = args["on"]
        elif a == "SYNC_CUE":
            if self.state == "NOT_ARMED":
                raise Refused("NOT_ARMED", "Camera is not armed")

            async def cue():
                await asyncio.sleep(max(0, args["atMonoMs"] - self.mono()) / 1000)
                self.cues.append((self.mono(), args.get("sound", False)))
                return {"flashMonoMs": self.cues[-1][0]}
            return cue()
        elif a == "ARM":
            self.state = "READY"
        elif a == "DISARM":
            self.state = "NOT_ARMED"
        elif a == "SET_NAME":
            self.name = args["name"]
        elif a == "PREVIEW_MODE":
            self.mode, self.quality = args["mode"], args.get("quality", self.quality)
        elif a == "PREPARE":
            async def ready():
                return {"ready": True, "issues": []}
            return ready()
        elif a == "LIST_CLIPS":
            return self.push_manifests()
        elif a == "TRANSFER":
            if args["clipId"] in self.gone or not any(c["clipId"] == args["clipId"] for c in self.sessions.get(sid, {}).get("clips", [])):
                raise Refused("UNKNOWN_CLIP", "No such clip")
            if busy and not args.get("whileRecording"):
                raise Refused("RECORDING", "Not possible while recording")
            if hold := self.hold():
                raise Refused("RECORDER_PRIORITY", hold)
            if args["clipId"] not in self.uploads:
                self.uploads[args["clipId"]] = True
                asyncio.create_task(self._upload(sid, args["clipId"], args.get("maxBytesPerSec")))
        elif a == "CANCEL_TRANSFER":
            c = self.uploads.get(args["clipId"])
            if hasattr(c, "close"):
                c.close()
        elif a == "DELETE_VERIFIED":
            for s in self.sessions.values():
                for c in s["clips"]:
                    if c["clipId"] in args["clipIds"] and c["clipId"] not in self.receipts:
                        raise Refused("NOT_VERIFIED", "Clip has no verified copy")
            return self.remove(args["clipIds"])
        elif a == "DIAGNOSTICS":
            async def log():
                return {"lines": [f"{self.name}: simulated log line"]}
            return log()
        return self.push_state()

    async def _start(self, sid, args):
        self.session = sid
        self.sessions[sid] = {"sessionName": args["sessionName"], "state": "START_PENDING", "startedUtcMs": int(time.time() * 1000),
                              "firstSampleMonoMs": None, "requestedStartMonoMs": args["startAtMonoMs"], "clips": []}
        self.rec = {"first": None, "last": None, "samples": 0, "requested": args["startAtMonoMs"]}
        self.state, self.error = "START_PENDING", None
        self.save()
        await self.push_state()
        await asyncio.sleep(max(0, args["startAtMonoMs"] - self.mono()) / 1000 + random.uniform(0.01, 0.06))
        if "fail-start" in self.faults:
            self.state, self.error = "ERROR", {"code": "CAMERA_ERROR", "message": "Simulated camera failure"}
            self.sessions[sid]["state"] = "ERROR"
            self.save()
            await self.push_state()
            raise Refused("CAMERA_ERROR", "Simulated camera failure")
        self.rec["first"] = self.rec["last"] = self.mono()
        self.sessions[sid].update(firstSampleMonoMs=self.rec["first"], state="RECORDING")
        self.state = "RECORDING"
        self.save()
        self.rec_task = asyncio.create_task(self._record(sid))
        await self.push_state()
        return {"firstSampleMonoMs": self.rec["first"]}

    async def _record(self, sid):
        begun = self.mono()
        while True:
            await asyncio.sleep(0.1)
            if "stall" in self.faults and self.rec["samples"] > 60:
                continue
            self.rec["last"] = self.mono()
            self.rec["samples"] = (self.rec["last"] - self.rec["first"]) * 30 // 1000
            if "interrupt" in self.faults and self.rec["samples"] > 60:
                self._cut(sid, begun)
                self.state = self.sessions[sid]["state"] = "INTERRUPTED"
                self.error = {"code": "CAMERA_INTERRUPTED", "message": "Simulated interruption"}
                self.save()
                await self.push_state()
                await self.push_manifests()
                return
            if self.mono() - begun >= self.segment * 1000:
                self._cut(sid, begun)
                begun = self.mono()
                await self.push_manifests()  # as real phones do after every finished file

    def _cut(self, sid, begun):
        s = self.sessions[sid]
        seq = len(s["clips"]) + 1
        d = self.dir / sid
        d.mkdir(exist_ok=True)
        path = d / f"{seq:06d}.mp4"
        base = (FIX / "clip.mp4").read_bytes()
        pad = max(16, self.clip_bytes - len(base))
        with open(path, "wb") as f:
            f.write(base)
            f.write(struct.pack(">I4s", 1, b"free") + struct.pack(">Q", pad + 16) if pad > 2**31 else struct.pack(">I4s", pad + 8, b"free"))
            left = pad
            while left:
                n = min(left, 1 << 22)
                f.write(os.urandom(n))
                left -= n
        import hashlib
        with open(path, "rb") as f:
            digest = hashlib.file_digest(f, "sha256").hexdigest()
        s["clips"].append({"clipId": str(uuid.uuid4()), "seq": seq, "file": path.name, "bytes": path.stat().st_size, "sha256": digest,
                           "startPtsUs": (begun - s["firstSampleMonoMs"]) * 1000, "startMonoMs": begun, "durationMs": self.mono() - begun,
                           "width": 320, "height": 180, "fps": 15, "codec": "h264", "rotation": 0,
                           "frames": 30, "gapBeforeUs": 0, "audioCodec": "aac", "recovered": False})
        self.save()

    async def _stop(self):
        sid = self.session
        if self.state == "START_PENDING":
            while self.state == "START_PENDING":
                await asyncio.sleep(0.02)
        self.state = "STOP_PENDING"
        await self.push_state()
        if self.rec_task:
            self.rec_task.cancel()
        self.state = "FINALISING"
        await self.push_state()
        last = self.sessions[sid]["clips"][-1] if self.sessions[sid]["clips"] else None
        self._cut(sid, last["startMonoMs"] + last["durationMs"] if last else self.rec["first"])
        self.state = self.sessions[sid]["state"] = "COMPLETE"
        self.save()
        await self.push_manifests()
        await self.push_state()
        return {"clips": len(self.sessions[sid]["clips"])}

    # ---- transfer ------------------------------------------------------------------
    async def _upload(self, sid, cid, limit=None):
        clip = next(c for c in self.sessions[sid]["clips"] if c["clipId"] == cid)
        conn = None
        try:
            conn = self.uploads[cid] = await self._open("transfer")
            await conn.send({"type": "UPLOAD_BEGIN", "sessionId": sid, "clipId": cid, "bytes": clip["bytes"], "sha256": clip["sha256"]})
            m, _ = await conn.recv()
            sent = 0
            with open(self.dir / sid / clip["file"], "rb") as f:
                while m["type"] in ("UPLOAD_STATUS", "CHUNK_ACK") and m["offset"] < clip["bytes"]:
                    f.seek(m["offset"])
                    if self.state in ACTIVE:
                        if self.hold():
                            break
                        await asyncio.sleep((512 << 10) / limit if limit else 0)
                    body = f.read(512 << 10 if self.state in ACTIVE else proto.CHUNK)
                    digest = proto.sha256_hex(body)
                    if "corrupt-chunk" in self.faults:
                        self.faults.discard("corrupt-chunk")
                        body = bytes([body[0] ^ 255]) + body[1:]
                    await conn.send({"type": "CHUNK", "clipId": cid, "offset": m["offset"], "sha256": digest}, body)
                    sent += 1
                    if "drop-transfer" in self.faults and sent == 2:
                        self.faults.discard("drop-transfer")
                        conn.w.transport.abort()
                    m, _ = await conn.recv()
            if m["type"] in ("CHUNK_ACK", "UPLOAD_STATUS") and m["offset"] == clip["bytes"]:
                await conn.send({"type": "UPLOAD_END", "clipId": cid})
                m, _ = await conn.recv()
            if m["type"] == "VERIFIED" and "lose-receipt" in self.faults:
                self.faults.discard("lose-receipt")
            elif m["type"] == "VERIFIED" and m["sha256"] == clip["sha256"]:
                self.receipts.add(cid)
                self.save()
                if self.direct:
                    await self.remove([cid])
            else:
                print(f"[{self.name}] upload {cid[:8]}: {m.get('code')}", flush=True)
        except (OSError, asyncio.IncompleteReadError, asyncio.TimeoutError, proto.ProtocolError) as e:
            print(f"[{self.name}] upload {cid[:8]} broke: {type(e).__name__}", flush=True)
        finally:
            self.uploads.pop(cid, None)
            if conn:
                conn.close()
            await self.push_state()


async def main():
    p = argparse.ArgumentParser(description="Simulated DenCam cameras")
    p.add_argument("--uri", action="append", default=[], help="pairing link; give one per camera because links are single use")
    p.add_argument("--count", type=int, default=None, help="number of already paired cameras to run")
    p.add_argument("--data", default="./sim-data")
    p.add_argument("--segment", type=float, default=3.0)
    p.add_argument("--clip-bytes", type=int, default=600_000)
    p.add_argument("--fault", action="append", default=[], metavar="N:NAME",
                   help="fail-start, interrupt, stall, corrupt-chunk, drop-transfer, freeze-preview, mute, hot, lose-receipt")
    p.add_argument("--battery", type=int, default=87)
    p.add_argument("--stdin", action="store_true", help="read 'offline N SECONDS' and 'pair URI' lines from stdin")
    a = p.parse_args()
    cams, tasks = [], []

    async def add(uri=None):
        i = len(cams) + 1
        cam = SimCamera(a.data, i, a.segment, a.clip_bytes, [f.split(":")[1] for f in a.fault if f.split(":")[0] == str(i)], battery=a.battery)
        cams.append(cam)
        if uri:
            await cam.pair(uri)
        else:
            cam.load_pairing()
        print(f"PAIRED {i} {cam.identity.device_id}", flush=True)
        tasks.append(asyncio.create_task(cam.run()))

    for uri in a.uri:
        await add(uri)
    for _ in range(len(a.uri), a.count or len(a.uri)):
        await add()
    if a.stdin:
        loop = asyncio.get_running_loop()
        sys.stdin.reconfigure(encoding="utf-8-sig")  # .NET Framework writes a byte order mark first
        while line := await loop.run_in_executor(None, sys.stdin.readline):
            w = line.split()
            if w[:1] == ["pair"]:
                await add(w[1])
            elif w[:1] == ["offline"]:
                asyncio.create_task(cams[int(w[1]) - 1].go_offline(float(w[2])))
        return
    await asyncio.gather(*tasks)


if __name__ == "__main__":
    try:
        asyncio.run(main())
    except KeyboardInterrupt:
        pass
