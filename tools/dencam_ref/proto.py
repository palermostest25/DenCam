"""Framing, identity, pairing and validation shared by the simulator and the reference Studio."""
import asyncio, base64, datetime, hashlib, json, os, pathlib, re, secrets, ssl, struct, tempfile, urllib.parse

from cryptography import x509
from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID

ROOT = pathlib.Path(__file__).resolve().parents[2]
VERSION = {"major": 1, "minor": 1}
CHUNK = 4 * 1024 * 1024
PRE_AUTH = (16 * 1024, 0)
POST_AUTH = (1024 * 1024, 8 * 1024 * 1024)
CODE_ALPHABET = "23456789ABCDEFGHJKMNPQRSTVWXYZ"


class ProtocolError(Exception):
    pass


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def encode_frame(header, body=b""):
    raw = json.dumps(header, separators=(",", ":"), ensure_ascii=False).encode()
    return struct.pack(">II", len(raw), len(body)) + raw + body


def _validator():
    try:
        import jsonschema
    except ImportError:
        return None
    schema = json.loads((ROOT / "protocol/schemas/dencam-v1.schema.json").read_text())
    return {k: jsonschema.Draft202012Validator(v) for k, v in schema["$defs"].items()}


VALIDATORS = _validator()


def validate(header):
    """Raises if a known message does not match the published schema."""
    if VALIDATORS and header.get("type") in VALIDATORS:
        errors = list(VALIDATORS[header["type"]].iter_errors(header))
        if errors:
            raise ProtocolError(f"{header['type']}: {errors[0].json_path} {errors[0].message}")


class Conn:
    def __init__(self, reader, writer, check=True):
        self.r, self.w, self.limits, self.check = reader, writer, PRE_AUTH, check
        self.lock = asyncio.Lock()

    async def send(self, header, body=b""):
        if self.check:
            validate(header)
        async with self.lock:
            self.w.write(encode_frame(header, body))
            await self.w.drain()

    async def recv(self):
        hl, bl = struct.unpack(">II", await self.r.readexactly(8))
        if hl == 0 or hl > self.limits[0] or bl > self.limits[1]:
            raise ProtocolError("frame limit")
        header = json.loads(await self.r.readexactly(hl))
        body = await self.r.readexactly(bl) if bl else b""
        if not isinstance(header, dict) or not isinstance(header.get("type"), str):
            raise ProtocolError("header")
        if self.check:
            validate(header)
        return header, body

    def close(self):
        try:
            self.w.close()
        except Exception:
            pass


def signature_payload(channel, device_id, nonce_b64, fingerprint):
    return f"dencam-v1\n{channel}\n{device_id}\n{nonce_b64}\n{fingerprint}".encode()


class DeviceIdentity:
    def __init__(self, key=None):
        self.key = key or ec.generate_private_key(ec.SECP256R1())
        self.spki = self.key.public_key().public_bytes(
            serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
        self.device_id = sha256_hex(self.spki)[:32]

    @classmethod
    def load(cls, path):
        path = pathlib.Path(path)
        if path.exists():
            return cls(serialization.load_pem_private_key(path.read_bytes(), None))
        me = cls()
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(me.key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                              serialization.NoEncryption()))
        path.chmod(0o600)
        return me

    def hello(self, channel, challenge, fingerprint, **info):
        sig = self.key.sign(signature_payload(channel, self.device_id, challenge["nonce"], fingerprint),
                            ec.ECDSA(hashes.SHA256()))
        return {"type": "HELLO", "protocol": VERSION, "channel": channel, "deviceId": self.device_id,
                "publicKey": base64.b64encode(self.spki).decode(), "signature": base64.b64encode(sig).decode(), **info}


def verify_hello(hello, nonce_b64, fingerprint):
    spki = base64.b64decode(hello["publicKey"], validate=True)
    if sha256_hex(spki)[:32] != hello["deviceId"]:
        return False
    key = serialization.load_der_public_key(spki)
    if not isinstance(key, ec.EllipticCurvePublicKey) or key.curve.name != "secp256r1":
        return False
    try:
        key.verify(base64.b64decode(hello["signature"], validate=True),
                   signature_payload(hello["channel"], hello["deviceId"], nonce_b64, fingerprint),
                   ec.ECDSA(hashes.SHA256()))
        return True
    except InvalidSignature:
        return False


class StudioIdentity:
    def __init__(self):
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "DenCam Studio")])
        now = datetime.datetime.now(datetime.timezone.utc)
        cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
                .serial_number(x509.random_serial_number()).not_valid_before(now - datetime.timedelta(days=1))
                .not_valid_after(now + datetime.timedelta(days=7300)).sign(key, hashes.SHA256()))
        self.fingerprint = sha256_hex(cert.public_bytes(serialization.Encoding.DER))
        self.studio_id = self.fingerprint[:32]
        self.ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "id.pem")
            with open(os.open(p, os.O_CREAT | os.O_WRONLY, 0o600), "wb") as f:
                f.write(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                          serialization.NoEncryption()) + cert.public_bytes(serialization.Encoding.PEM))
            self.ctx.load_cert_chain(p)


async def dial(host, port, fingerprint, check=True):
    """Open a pinned TLS connection; nothing is sent when the certificate does not match."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE  # replaced by the fingerprint pin below
    r, w = await asyncio.wait_for(asyncio.open_connection(host, port, ssl=ctx), 8)
    if sha256_hex(w.get_extra_info("ssl_object").getpeercert(True)) != fingerprint:
        w.close()
        raise ProtocolError("fingerprint mismatch")
    return Conn(r, w, check)


def new_code():
    return "".join(secrets.choice(CODE_ALPHABET) for _ in range(8))


def normalise_code(code):
    return re.sub(r"[\s-]", "", code).upper()


def build_pair_uri(hosts, port, fingerprint, token, name):
    q = urllib.parse.quote
    return f"dencam://pair?v=1&h={q(','.join(hosts), safe='')}&p={port}&fp={fingerprint}&t={token}&n={q(name, safe='')}"


def parse_pair_uri(uri):
    u = urllib.parse.urlsplit(uri)
    if u.scheme != "dencam" or u.netloc != "pair":
        raise ProtocolError("not a DenCam pairing link")
    q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
    hosts = [h for h in q.get("h", "").split(",") if h]
    port = int(q["p"]) if re.fullmatch(r"\d{1,5}", q.get("p", "")) else 0
    if q.get("v") != "1" or not 1 <= len(hosts) <= 8 or not all(re.fullmatch(r"[A-Za-z0-9.:%_-]{1,253}", h) for h in hosts) \
            or not 1 <= port <= 65535 or not re.fullmatch(r"[0-9a-f]{64}", q.get("fp", "")) \
            or not re.fullmatch(r"[0-9a-f]{32}", q.get("t", "")):
        raise ProtocolError("invalid pairing link")
    return {"hosts": hosts, "port": port, "fingerprint": q["fp"], "token": q["t"], "name": q.get("n", "")[:64]}


def sanitise(name):
    s = re.sub(r"[^A-Za-z0-9_-]", "-", name)
    s = re.sub(r"-+", "-", s).strip("-")[:48].rstrip("-")
    return s or "untitled"
