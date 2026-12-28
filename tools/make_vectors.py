"""Regenerates protocol/conformance/*.json vectors that need cryptography. The key below is a public test key."""
import base64, json
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from dencam_ref import proto

OUT = proto.ROOT / "protocol/conformance"
key = ec.derive_private_key(0x1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF, ec.SECP256R1())
me = proto.DeviceIdentity(key)
fp, nonce = "ab" * 32, base64.b64encode(bytes(range(32))).decode()
hello = me.hello("control", {"nonce": nonce}, fp, name="Vector", platform="android", model="Test", osVersion="1", appVersion="1.0.0")
json.dump({"fingerprint": fp, "nonce": nonce, "channel": "control", "deviceId": me.device_id,
           "publicKey": hello["publicKey"], "payload": proto.signature_payload("control", me.device_id, nonce, fp).decode(),
           "signature": hello["signature"], "wrongChannel": "transfer"}, open(OUT / "handshake.json", "w"), indent=1)
frames = [({"type": "PING", "id": 7}, b""), ({"type": "PREVIEW_ACK", "seq": 3}, b""), ({"type": "EVENT", "message": "é"}, b"\x00\x01\xff")]
json.dump([{"header": h, "bodyHex": b.hex(), "frameHex": proto.encode_frame(h, b).hex()} for h, b in frames],
          open(OUT / "frames.json", "w"), indent=1, ensure_ascii=False)
good = proto.build_pair_uri(["192.168.1.20", "fe80::1"], 47800, fp, "0f" * 16, "Booth Mac")
json.dump({"valid": [{"uri": good, **proto.parse_pair_uri(good)}],
           "invalid": ["https://example.com", "dencam://other?v=1", good.replace("v=1", "v=2"), good.replace("p=47800", "p=0"),
                       good.replace("p=47800", "p=70000"), good.replace(fp, fp[:-1]), good.replace("0f" * 16, "zz"),
                       good.replace("h=192.168.1.20%2Cfe80%3A%3A1", "h="), good.replace("192.168.1.20", "a%2Fb")],
           "codes": [{"input": "abcd-2345", "output": "ABCD2345"}, {"input": " ab cd23 45", "output": "ABCD2345"}]},
          open(OUT / "pairing.json", "w"), indent=1)
