"""A stand-in for the OBS WebSocket server (protocol 5), for tests only. Prints 'READY <port>'.

  python fake_obs.py --password secret [--port 0]
"""
import argparse, asyncio, base64, hashlib, json, os

import websockets


def digest(s):
    return base64.b64encode(hashlib.sha256(s.encode()).digest()).decode()


class FakeObs:
    def __init__(self, password):
        self.password, self.recording, self.streaming, self.scenes, self.inputs, self.clients = password, False, False, ["Scene"], {}, set()

    async def serve(self, ws):
        salt, challenge = (base64.b64encode(os.urandom(16)).decode() for _ in range(2))
        await ws.send(json.dumps({"op": 0, "d": {"obsWebSocketVersion": "5.5.0", "rpcVersion": 1, "authentication": {"challenge": challenge, "salt": salt}}}))
        m = json.loads(await ws.recv())
        if m["op"] != 1 or m["d"].get("authentication") != digest(digest(self.password + salt) + challenge):
            return await ws.close(4009, "Authentication failed.")
        await ws.send(json.dumps({"op": 2, "d": {"negotiatedRpcVersion": 1}}))
        self.clients.add(ws)
        try:
            async for raw in ws:
                d = json.loads(raw)["d"]
                code, comment, data = await self.handle(d["requestType"], d.get("requestData") or {})
                status = {"result": code == 100, "code": code, **({"comment": comment} if comment else {})}
                await ws.send(json.dumps({"op": 7, "d": {"requestType": d["requestType"], "requestId": d["requestId"], "requestStatus": status, "responseData": data}}))
        except websockets.ConnectionClosed:
            pass
        finally:
            self.clients.discard(ws)

    async def output(self, kind, want):
        name = kind.lower() + "ing" if kind == "Record" else "streaming"
        if getattr(self, "recording" if kind == "Record" else "streaming") == want:
            return (500, None, {}) if want else (501, None, {})
        setattr(self, "recording" if kind == "Record" else "streaming", want)
        event = json.dumps({"op": 5, "d": {"eventType": f"{kind}StateChanged", "eventIntent": 64, "eventData": {"outputActive": want, "outputState": "OBS_WEBSOCKET_OUTPUT_" + ("STARTED" if want else "STOPPED")}}})
        for c in self.clients:
            await c.send(event)
        print(name, want, flush=True)
        return 100, None, {}

    async def handle(self, t, a):
        if t in ("StartRecord", "StopRecord", "StartStream", "StopStream"):
            return await self.output(t.replace("Start", "").replace("Stop", ""), t.startswith("Start"))
        if t in ("GetRecordStatus", "GetStreamStatus"):
            return 100, None, {"outputActive": self.recording if "Record" in t else self.streaming}
        if t == "GetVideoSettings":
            return 100, None, {"baseWidth": 1280, "baseHeight": 720}
        if t == "CreateScene":
            if a["sceneName"] in self.scenes:
                return 601, "A source already exists by that scene name.", {}
            self.scenes.append(a["sceneName"])
            return 100, None, {}
        if t == "CreateInput":
            self.inputs[a["inputName"]] = a
            return 100, None, {"sceneItemId": 1}
        return 204, "Unknown request", {}


async def main():
    p = argparse.ArgumentParser()
    p.add_argument("--password", default="secret")
    p.add_argument("--port", type=int, default=0)
    a = p.parse_args()
    async with websockets.serve(FakeObs(a.password).serve, "127.0.0.1", a.port) as s:
        print("READY", s.sockets[0].getsockname()[1], flush=True)
        await asyncio.Future()


if __name__ == "__main__":
    asyncio.run(main())
