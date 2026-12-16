"""One-click encrypted primary-display snapshot per Wi-Fi phone request."""
import base64
import hashlib
import io
import os
import threading
import time

try:
    from cryptography.hazmat.primitives.asymmetric.x25519 import (
        X25519PrivateKey,
        X25519PublicKey,
    )
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from PIL import ImageGrab

    SCREEN_CAPTURE_AVAILABLE = True
except Exception:
    X25519PrivateKey = None
    X25519PublicKey = None
    AESGCM = None
    ImageGrab = None
    SCREEN_CAPTURE_AVAILABLE = False

MAX_SCREENSHOT_BYTES = 12 * 1024 * 1024
CHUNK_BYTES = 24576


def capture():
    """Capture the primary display as a high-quality JPEG image."""
    if not SCREEN_CAPTURE_AVAILABLE:
        raise RuntimeError("screen capture dependencies missing")
    with ImageGrab.grab(all_screens=False) as frame:
        frame.thumbnail((4096, 4096))
        rgb = frame.convert("RGB")
        width, height = rgb.size
        for quality, subsampling in ((90, 0), (82, 2), (72, 2)):
            with io.BytesIO() as buf:
                rgb.save(buf, format="JPEG", quality=quality, subsampling=subsampling)
                if buf.tell() <= MAX_SCREENSHOT_BYTES:
                    return buf.getvalue(), (width, height)
        raise ValueError("oversize")


class ScreenSession:
    """Stateless per-request X25519 + AES-GCM encrypted screenshot handler."""

    def __init__(self, log_cb=None):
        self._lock = threading.Lock()
        self._last_grab = -10.0
        self._log_cb = log_cb

    def handle(self, msg, send, current, grab=capture):
        rid = msg.get("id")
        if not isinstance(rid, str) or len(rid) != 36 or not current():
            return

        def reply(cmd, **fields):
            if current():
                send(dict(cmd=cmd, id=rid, **fields))

        cmd = msg.get("cmd")
        if cmd in ("screen_pair", "screen_take"):
            reply("screen_error", reason="upgrade")
            return
        if cmd != "screen_grab":
            return
        if not SCREEN_CAPTURE_AVAILABLE:
            reply("screen_error", reason="unavailable")
            return

        with self._lock:
            now = time.monotonic()
            if now - self._last_grab < 0.35:
                reply("screen_error", reason="busy")
                return
            self._last_grab = now

        try:
            peer_bytes = base64.b64decode(msg.get("key", ""), validate=True)
            peer = X25519PublicKey.from_public_bytes(peer_bytes)
            private = X25519PrivateKey.generate()
            token = rid.encode("ascii")
            session_key = hashlib.sha256(private.exchange(peer) + token).digest()

            result = grab()
            if isinstance(result, tuple):
                jpeg_bytes, size = result
            else:
                jpeg_bytes, size = result, None

            nonce = os.urandom(12)
            sealed = nonce + AESGCM(session_key).encrypt(nonce, jpeg_bytes, token)

            reply(
                "screen_key",
                key=base64.b64encode(private.public_key().public_bytes_raw()).decode("ascii"),
            )
            for start in range(0, len(sealed), CHUNK_BYTES):
                if not current():
                    return
                reply(
                    "screen_data",
                    data=base64.b64encode(sealed[start : start + CHUNK_BYTES]).decode("ascii"),
                )
            reply("screen_done")

            if self._log_cb is not None:
                kb = max(1, len(jpeg_bytes) // 1024)
                if size:
                    self._log_cb(f"已发送主屏幕截图（{size[0]}×{size[1]}，{kb} KB）")
                else:
                    self._log_cb(f"已发送主屏幕截图（{kb} KB）")
        except Exception as exc:
            if self._log_cb is not None:
                self._log_cb(f"截图失败：{exc}")
            reply("screen_error", reason="capture")
