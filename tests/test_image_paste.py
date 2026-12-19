"""Offline protocol tests. Neither the desktop clipboard nor SendInput is used."""
import ctypes
import io
import json
from pathlib import Path
import random
import socket
import struct
import sys
import threading
import unittest
from unittest.mock import Mock, patch
import uuid

from PIL import Image

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "server"))
import image_paste as ip
import mouse_server as ms


def encode(image, fmt="PNG", **options):
    with io.BytesIO() as buf:
        image.save(buf, format=fmt, **options)
        return buf.getvalue()


def line(**fields):
    return json.dumps(fields).encode() + b"\n"


def frame(data, rid, size=None, offset=0):
    return line(cmd="image_paste", id=rid, size=len(data) if size is None else size,
                length=len(data), offset=offset) + data


class ImageTests(unittest.TestCase):
    def test_png_bgr_alpha_and_padding(self):
        png = Image.new("RGBA", (2, 1))
        png.putdata([(255, 0, 0, 255), (0, 0, 0, 0)])
        dib = ip.to_dib(encode(png))
        self.assertEqual(struct.unpack("<IiiHHI", dib[:20]), (40, 2, 1, 1, 24, 0))
        self.assertEqual(dib[40:], b"\0\0\xff\xff\xff\xff\0\0")

    def test_jpeg_orientation(self):
        image = Image.new("RGB", (8, 3), "blue")
        exif = Image.Exif()
        exif[274] = 6
        dib = ip.to_dib(encode(image, "JPEG", exif=exif))
        self.assertEqual(struct.unpack("<ii", dib[4:12]), (3, 8))

    def test_reject_invalid_formats_and_pixel_limit(self):
        for data in (b"not an image", encode(Image.new("RGB", (3, 1)), "BMP"),
                     encode(Image.new("L", (8193, 1)))):
            with self.subTest(size=len(data)), self.assertRaises((OSError, ValueError)):
                ip.to_dib(data)

    def test_boundary_and_preserved_tail(self):
        rid = str(uuid.uuid4())
        upload = ip.ImageUpload(rid, 1)
        size = ip.MAX_IMAGE_BYTES
        tail = b'{"cmd":"ping"}\n'
        for offset in range(0, size, ip.CHUNK_BYTES):
            chunk = b"\n" * min(ip.CHUNK_BYTES, size - offset)
            buf = bytearray(chunk + tail)
            done = upload.receive(dict(id=rid, size=size, offset=offset, length=len(chunk)), None, buf)
            self.assertEqual(buf, tail)
            self.assertEqual(done, offset + len(chunk) == size)
        self.assertEqual(len(upload.data), 20 * 1024 * 1024)

    def test_short_reads_and_time_limits(self):
        rid = str(uuid.uuid4())
        conn = Mock()
        conn.recv.side_effect = [socket.timeout(), b"\xff", b"\n\0"]
        header = dict(id=rid, offset=0, size=5, length=5)
        upload = ip.ImageUpload(rid, 1)
        self.assertTrue(upload.receive(header, conn, bytearray(b"ab")))
        self.assertEqual(upload.data, b"ab\xff\n\0")
        self.assertEqual([call.args[0] for call in conn.recv.call_args_list], [3, 3, 2])
        for attr, duration in (("started", ip.TRANSFER_SECONDS), ("last_byte", ip.IDLE_SECONDS)):
            upload = ip.ImageUpload(rid, 1)
            setattr(upload, attr, getattr(upload, attr) - duration)
            with self.assertRaisesRegex(ip.FrameError, "timeout"):
                upload.check_timeout()

    def test_bad_headers_do_not_read_body(self):
        rid = str(uuid.uuid4())
        header = dict(id=rid, size=32, offset=0, length=32)
        for invalid in (dict(id="oops"), dict(size=0), dict(length=True), dict(length=-1),
                        dict(size=ip.MAX_IMAGE_BYTES + 1), dict(length=33), dict(offset=1),
                        dict(size=99999, length=ip.CHUNK_BYTES + 1), dict(id=str(uuid.uuid4()))):
            with self.subTest(invalid=invalid), self.assertRaises(ip.FrameError):
                ip.ImageUpload(rid, 1).receive({**header, **invalid}, None, bytearray())


@unittest.skipUnless(sys.platform == "win32", "Windows GlobalAlloc test")
class ClipboardTests(unittest.TestCase):
    """Use real HGLOBALs, substituting only the functions that touch the desktop."""

    def setUp(self):
        self.clip = ip.WindowsClipboard()
        self.kernel = self.clip.kernel
        self.clip.kernel = Mock(wraps=self.kernel)
        self.clip.user = Mock()
        self.clip.user.CreateWindowExW.return_value = 123
        self.clip.user.GetClipboardSequenceNumber.return_value = 1234
        self.dib = ip.to_dib(encode(Image.new("RGB", (17, 9), "orange")))

    def test_busy_then_success_transfers_memory(self):
        user = self.clip.user
        user.OpenClipboard.side_effect = (False, False, True)
        user.SetClipboardData.side_effect = lambda fmt, handle: handle
        with patch.object(ip.time, "sleep") as wait:
            self.assertEqual(self.clip.write(self.dib), 1234)
            self.assertEqual(wait.call_count, 2)
        fmt, handle = user.SetClipboardData.call_args.args
        self.assertEqual(fmt, 8)
        try:
            self.clip.kernel.GlobalFree.assert_not_called()
            address = self.kernel.GlobalLock(handle)
            self.assertTrue(address)
            try:
                self.assertEqual(ctypes.string_at(address, len(self.dib)), self.dib)
            finally:
                self.kernel.GlobalUnlock(handle)
        finally:
            self.kernel.GlobalFree(handle)
        user.CloseClipboard.assert_called_once()
        user.DestroyWindow.assert_called_once_with(123)

    def test_publish_failure_frees_memory_and_closes(self):
        self.clip.user.SetClipboardData.return_value = None
        with self.assertRaises(OSError):
            self.clip.write(self.dib)
        self.clip.kernel.GlobalFree.assert_called_once()
        self.clip.user.CloseClipboard.assert_called_once()
        self.clip.user.DestroyWindow.assert_called_once_with(123)

    def test_busy_clipboard_is_never_emptied(self):
        self.clip.user.OpenClipboard.return_value = False
        with patch.object(ip.time, "sleep"), self.assertRaises(OSError):
            self.clip.write(self.dib)
        self.clip.kernel.GlobalFree.assert_called_once()
        self.clip.user.EmptyClipboard.assert_not_called()
        self.clip.user.CloseClipboard.assert_not_called()


class ReceiverTests(unittest.TestCase):
    def setUp(self):
        self.server = ms.WifiMouseServer(dry_run=True, enable_ble=False)
        self.mouse = self.server.mouse
        self.mouse._send_inputs = Mock(side_effect=lambda *events: len(events))
        self.clip = ip.WindowsClipboard.__new__(ip.WindowsClipboard)
        self.clip.user = Mock()
        self.clip.user.GetForegroundWindow.return_value = 77
        self.clip.user.GetClipboardSequenceNumber.return_value = 45
        self.clip.user.IsClipboardFormatAvailable.side_effect = lambda fmt: fmt == ip.CF_DIB
        self.clip.write = Mock(return_value=45)
        self.server.clipboard = self.clip
        self.rid = str(uuid.uuid4()).upper()
        self.png = encode(Image.new("RGB", (5, 3), "red"))
        self.client, self.peer = socket.socketpair()
        self.client.settimeout(4)
        self.reader = self.client.makefile("rb")
        self.server.active_tcp_conn = self.peer
        self.thread = threading.Thread(target=self.server._handle_tcp_client,
                                       args=(self.peer, ("127.0.0.1", 1)), daemon=True)
        self.thread.start()
        welcome = self.reply("welcome")
        for key in ("image_paste_v1", "keyboard_input", "text_enter"):
            self.assertIs(welcome[key], True)

    def tearDown(self):
        self.reader.close()
        self.client.close()
        self.thread.join(2)
        self.server.stop()
        self.assertFalse(self.thread.is_alive())

    def reply(self, cmd="image_paste_result"):
        msg = json.loads(self.reader.readline())
        self.assertEqual(msg["cmd"], cmd)
        if cmd == "image_paste_result":
            self.assertEqual(msg["id"], self.rid)
        return msg

    def test_large_image_with_interleaved_controls(self):
        noise = random.Random(54).randbytes(1024 * 1024 * 3)
        data = encode(Image.frombytes("RGB", (1024, 1024), noise))
        self.assertGreater(len(data), 3 * 1024 * 1024)
        first = frame(data[:ip.CHUNK_BYTES], self.rid, len(data))
        for piece in (first[:3], first[3:120], first[120:512], first[512:]):
            self.client.sendall(piece)
        self.client.sendall(b'left_down' + b'\n' + line(cmd="ping") +
                            line(cmd="input_text", text="测试🙂", id="42") + line(cmd="left_up"))
        self.reply("pong")
        self.assertTrue(self.reply("input_text_result")["ok"])
        self.clip.write.assert_not_called()
        for pos in range(ip.CHUNK_BYTES, len(data), ip.CHUNK_BYTES):
            part = data[pos:pos + ip.CHUNK_BYTES]
            self.client.sendall(frame(part, self.rid, len(data), pos))
        self.client.sendall(line(cmd="ping"))
        self.assertTrue(self.reply()["ok"])
        self.reply("pong")
        self.assertFalse(self.mouse.left_down_state)
        self.clip.write.assert_called_once_with(ip.to_dib(data))
        events = self.mouse._send_inputs.call_args.args
        self.assertEqual([(event.ki.wVk, event.ki.dwFlags) for event in events],
                         [(ms.VK_CONTROL, 0), (ms.VK_V, 0),
                          (ms.VK_V, ms.KEYEVENTF_KEYUP), (ms.VK_CONTROL, ms.KEYEVENTF_KEYUP)])

    def test_embedded_commands_never_execute_and_stream_recovers(self):
        bad = b"\0\xff\n" + line(cmd="left_down") + line(cmd="input_text_enter", text="bad", id="3")
        self.client.sendall(frame(bad, self.rid) + line(cmd="ping"))
        self.assertEqual(self.reply()["reason"], "decode")
        self.reply("pong")
        self.mouse._send_inputs.assert_not_called()
        self.clip.write.assert_not_called()
        self.client.sendall(frame(self.png, self.rid) + line(cmd="ping"))
        self.assertTrue(self.reply()["ok"])
        self.reply("pong")
        self.mouse._send_inputs.assert_called_once()

    def test_invalid_frame_closes_connection_safely(self):
        self.client.sendall(frame(b"\nleft_down\n", self.rid, ip.MAX_IMAGE_BYTES + 1))
        self.assertEqual(self.reply()["reason"], "size")
        self.assertFalse(self.reader.readline())
        self.mouse._send_inputs.assert_not_called()

    def test_truncated_upload(self):
        self.client.sendall(frame(self.png, self.rid)[:-2])
        self.client.shutdown(socket.SHUT_WR)
        self.assertEqual(self.reply()["reason"], "truncated")
        self.clip.write.assert_not_called()

    def test_mid_frame_idle_timeout_and_button_release(self):
        with patch.object(ip, "IDLE_SECONDS", 0.05):
            self.client.sendall(line(cmd="left_down") + frame(self.png, self.rid)[:-3])
            self.assertEqual(self.reply()["reason"], "timeout")
            self.thread.join(2)
        self.assertFalse(self.mouse.left_down_state)
        self.clip.write.assert_not_called()

    def test_unavailable_receiver_never_executes_payload(self):
        self.server.clipboard = None
        self.client.sendall(frame(b"\npaste\n", self.rid))
        self.assertEqual(self.reply()["reason"], "unavailable")
        self.mouse._send_inputs.assert_not_called()

    def test_clipboard_failure_or_change_skips_paste(self):
        self.clip.write.side_effect = OSError("busy")
        self.client.sendall(frame(self.png, self.rid))
        self.assertEqual(self.reply()["reason"], "clipboard")
        self.clip.write.side_effect = None
        # Sequence bump from Windows clipboard history/listeners must still paste if image remains.
        self.clip.user.GetClipboardSequenceNumber.return_value = 46
        self.clip.user.IsClipboardFormatAvailable.side_effect = lambda fmt: fmt == ip.CF_BITMAP
        self.client.sendall(frame(self.png, self.rid))
        self.assertTrue(self.reply()["ok"])
        self.mouse._send_inputs.assert_called_once()
        # Missing image formats in clipboard should still cancel paste.
        self.mouse._send_inputs.reset_mock()
        self.clip.user.IsClipboardFormatAvailable.side_effect = lambda fmt: False
        self.client.sendall(frame(self.png, self.rid))
        self.assertEqual(self.reply()["reason"], "changed")
        self.mouse._send_inputs.assert_not_called()

    def test_focus_or_session_changed(self):
        self.clip.user.GetForegroundWindow.side_effect = [77, 77, 19]
        self.client.sendall(frame(self.png, self.rid))
        self.assertEqual(self.reply()["reason"], "focus")
        self.mouse._send_inputs.assert_not_called()
        self.clip.user.GetForegroundWindow.side_effect = None
        self.clip.write.reset_mock()
        upload = ip.ImageUpload(self.rid, 77)
        upload.data.extend(self.png)
        self.assertEqual(self.clip.paste(upload, self.mouse.paste, lambda: False), "focus")
        self.clip.write.assert_not_called()

    def test_partial_sendinput_releases_keys_without_retry(self):
        self.mouse._send_inputs.side_effect = [2, 2]
        with patch.object(ip.time, "sleep") as delay:
            self.client.sendall(frame(self.png, self.rid))
            self.assertEqual(self.reply()["reason"], "input")
            delay.assert_called_once_with(0.1)
        releases = self.mouse._send_inputs.call_args.args
        self.assertEqual([i.ki.wVk for i in releases], [ms.VK_V, ms.VK_CONTROL])
        self.assertTrue(all(i.ki.dwFlags == ms.KEYEVENTF_KEYUP for i in releases))

    def test_legacy_keyboard_and_ble_remain_separate(self):
        self.client.sendall(line(cmd="input_text_enter", id="9", text="abc"))
        self.assertTrue(self.reply("input_text_result")["ok"])
        self.assertEqual(self.mouse._send_inputs.call_args.args[-1].ki.wVk, ms.VK_RETURN)
        self.server.handle_ble_command("right_down")
        self.assertTrue(self.mouse.right_down_state)
        self.server.handle_ble_command('{"cmd":"right_up"}')
        self.assertFalse(self.mouse.right_down_state)
        self.server.handle_ble_command('{"cmd":"image_paste"}')
        self.clip.write.assert_not_called()


if __name__ == "__main__":
    unittest.main()
