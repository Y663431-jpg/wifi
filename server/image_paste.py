"""Length-framed Wi-Fi uploads and native Windows CF_DIB clipboard support."""
import ctypes
import ctypes.wintypes as wt
import io
import socket
import time
import uuid

try:
    from PIL import Image, ImageOps
except ImportError:
    Image = ImageOps = None

MAX_IMAGE_BYTES = 20 * 1024 * 1024
CHUNK_BYTES = 64 * 1024
MAX_PIXELS = 4096 * 4096
IDLE_SECONDS = 5.0
TRANSFER_SECONDS = 20.0
CF_BITMAP = 2
CF_DIB = 8
GMEM_MOVEABLE = 0x0002
HWND_MESSAGE = -3


class FrameError(ValueError):
    """The TCP stream may still contain binary data. Do not parse it as commands."""


class ImageUpload:
    """One in-flight image on a control connection, with commands allowed between chunks."""

    def __init__(self, request_id, target):
        self.id = request_id if isinstance(request_id, str) and len(request_id) == 36 else ""
        self.target = target
        self.data = bytearray()
        self.size = None
        self.started = self.last_byte = time.monotonic()

    def check_timeout(self):
        now = time.monotonic()
        if now - self.started >= TRANSFER_SECONDS or now - self.last_byte >= IDLE_SECONDS:
            raise FrameError("timeout")

    def receive(self, header, conn, buffer):
        """Consume exactly one body, including bytes already read with the JSON line."""
        self.check_timeout()
        try:
            valid_id = str(uuid.UUID(self.id)) == self.id.lower()
        except ValueError:
            valid_id = False
        size, offset, length = (header.get(k) for k in ("size", "offset", "length"))
        if not valid_id or header.get("id") != self.id or any(
            type(v) is not int for v in (size, offset, length)
        ):
            raise FrameError("invalid")
        if not 0 < size <= MAX_IMAGE_BYTES:
            raise FrameError("size")
        if (self.size is not None and self.size != size) or offset != len(self.data):
            raise FrameError("invalid")
        if not 0 < length <= min(CHUNK_BYTES, size - offset):
            raise FrameError("invalid")

        self.size = size
        take = min(length, len(buffer))
        if take:
            self.data.extend(buffer[:take])
            del buffer[:take]
            self.last_byte = time.monotonic()
        remaining = length - take
        while remaining:
            self.check_timeout()
            try:
                chunk = conn.recv(remaining)
            except socket.timeout:
                continue
            if not chunk:
                raise FrameError("truncated")
            self.check_timeout()
            self.data.extend(chunk)
            remaining -= len(chunk)
            self.last_byte = time.monotonic()
        return len(self.data) == size


def to_dib(data):
    """Restrict decoders and dimensions before loading pixels. CF_DIB uses 24-bit BGR."""
    with io.BytesIO(data) as source, Image.open(source, formats=("JPEG", "PNG")) as frame:
        if max(frame.size) > 8192 or frame.width * frame.height > MAX_PIXELS:
            raise ValueError("too many pixels")
        ImageOps.exif_transpose(frame, in_place=True)
        if "A" in frame.getbands() or "transparency" in frame.info:
            rgba = frame.convert("RGBA")
            rgb = Image.new("RGB", rgba.size, "white")
            rgb.paste(rgba, mask=rgba.getchannel("A"))
        else:
            rgb = frame.convert("RGB")
        with io.BytesIO() as bmp:
            rgb.save(bmp, format="BMP")
            return bmp.getvalue()[14:]  # skip BITMAPFILEHEADER, retain BITMAPINFOHEADER


class WindowsClipboard:
    """Use an owned, message-only window so opening the clipboard never takes focus."""

    def __init__(self):
        user = self.user = ctypes.WinDLL("user32", use_last_error=True)
        kernel = self.kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        user.CreateWindowExW.argtypes = (
            wt.DWORD, wt.LPCWSTR, wt.LPCWSTR, wt.DWORD,
            ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
            wt.HWND, wt.HMENU, wt.HINSTANCE, wt.LPVOID,
        )
        user.CreateWindowExW.restype = wt.HWND
        user.DestroyWindow.argtypes = (wt.HWND,)
        user.DestroyWindow.restype = wt.BOOL
        user.GetForegroundWindow.argtypes = ()
        user.GetForegroundWindow.restype = wt.HWND
        user.GetClipboardSequenceNumber.argtypes = ()
        user.GetClipboardSequenceNumber.restype = wt.DWORD
        user.IsClipboardFormatAvailable.argtypes = (wt.UINT,)
        user.IsClipboardFormatAvailable.restype = wt.BOOL
        user.OpenClipboard.argtypes = (wt.HWND,)
        user.OpenClipboard.restype = wt.BOOL
        user.EmptyClipboard.argtypes = ()
        user.EmptyClipboard.restype = wt.BOOL
        user.SetClipboardData.argtypes = (wt.UINT, wt.HANDLE)
        user.SetClipboardData.restype = wt.HANDLE
        user.CloseClipboard.argtypes = ()
        user.CloseClipboard.restype = wt.BOOL
        kernel.GlobalAlloc.argtypes = (wt.UINT, ctypes.c_size_t)
        kernel.GlobalAlloc.restype = wt.HGLOBAL
        kernel.GlobalLock.argtypes = (wt.HGLOBAL,)
        kernel.GlobalLock.restype = wt.LPVOID
        kernel.GlobalUnlock.argtypes = (wt.HGLOBAL,)
        kernel.GlobalUnlock.restype = wt.BOOL
        kernel.GlobalFree.argtypes = (wt.HGLOBAL,)
        kernel.GlobalFree.restype = wt.HGLOBAL

    def write(self, dib):
        user, kernel = self.user, self.kernel
        owner = user.CreateWindowExW(0, "STATIC", None, 0, 0, 0, 0, 0, HWND_MESSAGE, None, None, None)
        if not owner:
            raise ctypes.WinError(ctypes.get_last_error())
        handle = None
        try:
            handle = kernel.GlobalAlloc(GMEM_MOVEABLE, len(dib))
            if not handle:
                raise ctypes.WinError(ctypes.get_last_error())
            address = kernel.GlobalLock(handle)
            if not address:
                raise ctypes.WinError(ctypes.get_last_error())
            try:
                ctypes.memmove(address, dib, len(dib))
            finally:
                ctypes.set_last_error(0)
                if not kernel.GlobalUnlock(handle) and ctypes.get_last_error():
                    raise ctypes.WinError(ctypes.get_last_error())

            # Clipboard managers can briefly hold the lock. Prepare memory before emptying.
            for attempt in range(10):
                if user.OpenClipboard(owner):
                    break
                if attempt == 9:
                    raise ctypes.WinError(ctypes.get_last_error())
                time.sleep(0.015)
            try:
                if not user.EmptyClipboard() or not user.SetClipboardData(CF_DIB, handle):
                    raise ctypes.WinError(ctypes.get_last_error())
                handle = None  # Windows now owns it, even if CloseClipboard fails.
                sequence = user.GetClipboardSequenceNumber()
            finally:
                if not user.CloseClipboard():
                    raise ctypes.WinError(ctypes.get_last_error())
            return sequence
        finally:
            if handle:
                kernel.GlobalFree(handle)
            user.DestroyWindow(owner)

    def has_image(self):
        return bool(
            self.user.IsClipboardFormatAvailable(CF_DIB)
            or self.user.IsClipboardFormatAvailable(CF_BITMAP)
        )

    def paste(self, upload, send_paste, current):
        try:
            dib = to_dib(upload.data)
        except Exception:
            return "decode"
        if not current() or not upload.target or self.user.GetForegroundWindow() != upload.target:
            return "focus"
        try:
            self.write(dib)
        except OSError:
            return "clipboard"
        time.sleep(0.1)
        if not current() or self.user.GetForegroundWindow() != upload.target:
            return "focus"
        if not self.has_image():
            return "changed"
        return "" if send_paste() else "input"
