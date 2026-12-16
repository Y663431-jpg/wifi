"""One authenticated primary-display snapshot per foreground phone request."""
import base64
import hashlib
import hmac
import io
import os
import secrets
import threading
import time
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from PIL import ImageGrab

def capture():
    with ImageGrab.grab(all_screens=False) as frame:
        frame.thumbnail((4096, 4096))
        with io.BytesIO() as buf:
            frame.convert("RGB").save(buf, format="JPEG", quality=92, subsampling=0)
            if buf.tell() > 12 * 1024 * 1024:
                raise ValueError("oversize")
            return buf.getvalue()

class ScreenSession:
    def __init__(self):
        self.key = None
        self.deadline = 0
        self.paired = False
        self.closed = threading.Event()
        self.closed.set()
        self.count = 0
        self.last = -10

    def handle(self, msg, send, show, current, grab=capture):
        rid = msg.get("id")
        if not isinstance(rid, str) or len(rid) != 36 or not current():
            return
        def reply(cmd, **fields):
            if current():
                send(dict(cmd=cmd, id=rid, **fields))
        try:
            if msg["cmd"] == "screen_pair":
                if time.monotonic() - self.last < 2 or not show:
                    reply("screen_error", reason="busy")
                    return
                self.last = time.monotonic()
                self.paired = False
                peer = X25519PublicKey.from_public_bytes(base64.b64decode(msg["key"], validate=True))
                private = X25519PrivateKey.generate()
                pin = f"{secrets.randbelow(1000000):06d}"
                self.key = hashlib.sha256(private.exchange(peer) + pin.encode()).digest()
                self.deadline = time.monotonic() + 90
                self.closed = threading.Event()
                self.count = 0
                self.pending = rid
                show(self, pin)
                reply("screen_challenge", key=base64.b64encode(private.public_key().public_bytes_raw()).decode())
                return
            token = rid.encode("ascii")
            if (self.key is None or (not self.paired and (time.monotonic() > self.deadline or rid != self.pending))
                or not hmac.compare_digest(hmac.digest(self.key, token, "sha256"), base64.b64decode(msg.get("proof",""), validate=True))):
                self.key = None
                reply("screen_error", reason="pair")
                return
            if time.monotonic() - getattr(self,"last_grab",-10) < 0.8:
                reply("screen_error",reason="busy")
                return
            self.paired = True
            if not self.closed.wait(1.5) or not current():
                reply("screen_error",reason="busy")
                return
            time.sleep(0.13)
            self.last_grab = time.monotonic()
            nonce = os.urandom(12)
            sealed = nonce + AESGCM(self.key).encrypt(nonce, grab(), token)
            for start in range(0, len(sealed), 24576):
                if not current():
                    return
                reply("screen_data", data=base64.b64encode(sealed[start:start+24576]).decode())
            reply("screen_done")
        except Exception:
            reply("screen_error", reason="capture")
