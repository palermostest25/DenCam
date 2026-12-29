"""Reference Studio: enough of the desktop side to drive a real camera app end to end in tests."""
import asyncio, base64, json, os, pathlib, secrets, time, uuid

from . import proto


def mono():
    return time.monotonic() * 1000


class CameraLink:
    def __init__(self, studio, hello, conn):
        self.studio, self.hello, self.conn = studio, hello, conn
        self.device_id = hello["deviceId"]
        self.state = self.health = self.caps = None
        self.states, self.events, self.manifests, self.previews = [], [], {}, []
        self.pings, self.samples = {}, []
        self.pending, self.changed = {}, asyncio.Event()
        self.last_seen = mono()

    @property
    def offset(self):
        return min(self.samples)[1] if self.samples else None

    async def command(self, action, session=None, args=None, cid=None, timeout=30, expires=None):
        """Returns (ack, result); result is None when the camera refused."""
        cid = cid or str(uuid.uuid4())
        loop = asyncio.get_running_loop()
        self.pending[cid] = (loop.create_future(), loop.create_future())
        ack, res = self.pending[cid]
        msg = {"type": "COMMAND", "id": cid, "action": action, "args": args or {}, "sessionId": session}
        if expires is not None:
            msg["expiresAtMonoMs"] = int(expires)
        await self.conn.send(msg)
        a = await asyncio.wait_for(ack, timeout)
        return (a, await asyncio.wait_for(res, timeout)) if a["accepted"] else (a, None)

    async def wait(self, predicate, timeout=30, what="condition"):
        end = time.monotonic() + timeout
        while not predicate(self):
            left = end - time.monotonic()
            if left <= 0:
                raise TimeoutError(f"{what}; last state {self.state}")
            self.changed.clear()
            try:
                await asyncio.wait_for(self.changed.wait(), min(left, 1))
            except asyncio.TimeoutError:
                pass

    async def wait_state(self, *names, timeout=30):
        await self.wait(lambda c: c.state and c.state["state"] in names, timeout, f"state {names}")


class RefStudio:
    def __init__(self, dest, name="Reference Studio", host="0.0.0.0"):
        self.identity, self.name, self.host = proto.StudioIdentity(), name, host
        self.dest = pathlib.Path(dest)
        self.paired, self.links, self.offer = {}, {}, None
        self.requested, self.verified = {}, {}
        self.corrupt_reply = None
        self.conns = set()
        self.joined = asyncio.Event()

    async def start(self, port=0):
        self.server = await asyncio.start_server(self._serve, self.host, port, ssl=self.identity.ctx, limit=2**20)
        self.port = self.server.sockets[0].getsockname()[1]
        return self

    async def stop(self):
        self.server.close()
        self.drop_all()

    def drop_all(self):
        for c in list(self.conns):
            c.w.transport.abort()

    def new_offer(self, hosts):
        self.offer = {"token": secrets.token_hex(16), "code": proto.new_code(), "until": mono() + 300_000, "tries": 5}
        return proto.build_pair_uri(hosts, self.port, self.identity.fingerprint, self.offer["token"], self.name)

    def _redeem(self, p):
        o = self.offer
        if not o or mono() > o["until"]:
            return False
        ok = secrets.compare_digest(str(p.get("token", "")), o["token"]) or \
            secrets.compare_digest(proto.normalise_code(str(p.get("code", ""))), o["code"])
        o["tries"] -= 1
        if ok or o["tries"] <= 0:
            self.offer = None
        return ok

    async def _serve(self, r, w):
        conn = proto.Conn(r, w)
        self.conns.add(conn)
        try:
            await self._session(conn)
        except (asyncio.IncompleteReadError, ConnectionError, asyncio.TimeoutError):
            pass
        finally:
            self.conns.discard(conn)
            conn.close()

    async def _session(self, conn):
        nonce = base64.b64encode(os.urandom(32)).decode()
        await conn.send({"type": "CHALLENGE", "protocol": proto.VERSION, "studioId": self.identity.studio_id,
                         "studioName": self.name, "nonce": nonce})
        hello, _ = await asyncio.wait_for(conn.recv(), 10)

        async def refuse(code, message):
            await conn.send({"type": "ERROR", "code": code, "message": message})

        if hello["type"] != "HELLO":
            return await refuse("BAD_REQUEST", "HELLO expected")
        if hello["protocol"]["major"] != 1:
            return await refuse("PROTOCOL_VERSION", "Protocol v1 required")
        if not proto.verify_hello(hello, nonce, self.identity.fingerprint):
            return await refuse("BAD_SIGNATURE", "Signature rejected")
        did = hello["deviceId"]
        if hello.get("pairing") and hello["channel"] == "control":
            if not self._redeem(hello["pairing"]):
                return await refuse("PAIRING_REJECTED", "Pairing code is wrong or expired")
            self.paired[did] = hello["publicKey"]
        if did not in self.paired:
            return await refuse("NOT_PAIRED", "This phone is not paired")
        conn.limits = proto.POST_AUTH
        await conn.send({"type": "WELCOME", "studioId": self.identity.studio_id, "studioName": self.name,
                         "paired": True, "heartbeatMs": 1500})
        await {"control": self._control, "preview": self._preview, "transfer": self._transfer}[hello["channel"]](conn, hello)

    async def _control(self, conn, hello):
        old = self.links.get(hello["deviceId"])
        link = CameraLink(self, hello, conn)
        if old:
            old.conn.close()
            link.previews, link.previous = old.previews, old
        self.links[link.device_id] = link
        self.joined.set()

        async def pinger():
            n = 0
            while True:
                n += 1
                link.pings[n] = mono()
                await conn.send({"type": "PING", "id": n})
                await asyncio.sleep(0.1 if n < 8 else 1.5)
        task = asyncio.create_task(pinger())
        try:
            while True:
                m, _ = await conn.recv()
                link.last_seen = mono()
                t = m["type"]
                if t == "PONG":
                    t0 = link.pings.pop(m["id"], None)
                    if t0:
                        now = mono()
                        link.samples = (link.samples + [(now - t0, m["monoMs"] - (t0 + now) / 2)])[-16:]
                elif t == "STATE":
                    if link.state and m["seq"] <= link.state["seq"]:
                        raise proto.ProtocolError("STATE seq went backwards")
                    link.state = m
                    link.states.append((mono(), m))
                elif t == "HEALTH":
                    link.health = m
                elif t == "CAPABILITIES":
                    link.caps = m
                elif t == "MANIFEST":
                    link.manifests[m["sessionId"]] = m
                elif t == "EVENT":
                    link.events.append(m)
                elif t in ("ACK", "RESULT") and m["commandId"] in link.pending:
                    fut = link.pending[m["commandId"]][t == "RESULT"]
                    if not fut.done():
                        fut.set_result(m)
                link.changed.set()
        finally:
            task.cancel()

    async def _preview(self, conn, hello):
        while True:
            m, body = await conn.recv()
            if m["type"] == "PREVIEW":
                link = self.links.get(hello["deviceId"])
                if link:
                    link.previews.append((mono(), m, body))
                    del link.previews[:-20]
                    link.changed.set()
                await conn.send({"type": "PREVIEW_ACK", "seq": m["seq"]})

    async def _transfer(self, conn, hello):
        m, _ = await conn.recv()
        cid = m["clipId"]
        clip = next((c for s in self.links[hello["deviceId"]].manifests.values() if s["sessionId"] == m["sessionId"]
                     for c in s["clips"] if c["clipId"] == cid), None)
        fut = self.requested.get(cid)
        if not clip or not fut or clip["bytes"] != m["bytes"] or clip["sha256"] != m["sha256"]:
            return await conn.send({"type": "UPLOAD_ERROR", "clipId": cid, "code": "NOT_REQUESTED",
                                    "message": "Unexpected upload", "retryable": False})
        self.dest.mkdir(parents=True, exist_ok=True)
        part = self.dest / f"{cid}.part"
        offset = part.stat().st_size if part.exists() else 0
        await conn.send({"type": "UPLOAD_STATUS", "clipId": cid, "offset": offset})
        self.verified.setdefault("resumed_from", {}).setdefault(cid, []).append(offset)
        with open(part, "ab") as f:
            while True:
                m, body = await conn.recv()
                if m["type"] == "UPLOAD_END":
                    break
                if m["offset"] != offset or proto.sha256_hex(body) != m["sha256"]:
                    return await conn.send({"type": "UPLOAD_ERROR", "clipId": cid, "code": "BAD_OFFSET" if m["offset"] != offset else "CHUNK_HASH",
                                            "message": "Chunk rejected", "retryable": True})
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
                offset += len(body)
                if self.corrupt_reply and self.corrupt_reply(offset):
                    conn.w.transport.abort()
                    return
                await conn.send({"type": "CHUNK_ACK", "clipId": cid, "offset": offset})
        if offset != clip["bytes"] or proto.sha256_hex(part.read_bytes()) != clip["sha256"]:
            part.unlink()
            return await conn.send({"type": "UPLOAD_ERROR", "clipId": cid, "code": "FILE_HASH",
                                    "message": "File hash mismatch", "retryable": True})
        out = self.dest / f"{clip['seq']:06d}-{cid[:8]}.mp4"
        part.rename(out)
        await conn.send({"type": "VERIFIED", "clipId": cid, "sha256": clip["sha256"]})
        if not fut.done():
            fut.set_result(out)

    async def transfer(self, link, session, clip_id, timeout=120, **extra):
        self.requested[clip_id] = asyncio.get_running_loop().create_future()
        ack, _ = await link.command("TRANSFER", session, {"clipId": clip_id, **extra})
        if not ack["accepted"]:
            raise proto.ProtocolError(f"TRANSFER refused: {ack}")
        return await asyncio.wait_for(self.requested[clip_id], timeout)

    async def record_start(self, link, name="Test", lead_ms=1500, session=None):
        session = session or str(uuid.uuid4())
        ack, res = await link.command("START_AT", session, {"sessionName": name,
                                      "startAtMonoMs": int(mono() + link.offset + lead_ms)})
        return session, ack, res


def dump(obj):
    return json.dumps(obj, indent=1)
