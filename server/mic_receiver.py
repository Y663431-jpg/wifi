"""Low-latency UDP wireless microphone receiver for Windows VB-CABLE virtual audio."""
import socket
import struct
import threading
import time
from typing import Callable, Optional, Tuple

try:
    import numpy as np
except ImportError:
    np = None

try:
    import sounddevice as sd
except Exception:
    sd = None

UDP_MIC_PORT = 50003
MIC_MAGIC = b"WMIC"
MIC_HEADER_STRUCT = struct.Struct("<4sI")
MIC_HEADER_BYTES = MIC_HEADER_STRUCT.size  # 8 bytes
MIC_SAMPLE_RATE = 48000
MIC_CHANNELS = 1
MIC_FRAME_SAMPLES = 480  # 10 ms at 48000 Hz
MIC_FRAME_BYTES = MIC_FRAME_SAMPLES * 2  # 960 bytes (Int16 Mono)
MIC_PACKET_BYTES = MIC_HEADER_BYTES + MIC_FRAME_BYTES  # 968 bytes (< MTU)

# Adaptive jitter buffer parameters:
# - Default low-latency prefill: 40 ms (4 frames) for smooth 10ms-paced senders.
# - Burst headroom up to 240 ms (24 frames) so 100ms batched senders (e.g. iOS installTap)
#   never suffer periodic overflow cuts while still capping runaway latency.
DEFAULT_TARGET_FRAMES = 4
DEFAULT_MAX_FRAMES = 24
DEFAULT_TRIM_TO_FRAMES = 12
MAX_SEQ_JUMP_FRAMES = 50
UNDERRUN_RESET_FRAMES = 15


def _seq_diff(a: int, b: int) -> int:
    """Signed 32-bit sequence delta (a - b) with wrap-around handling."""
    diff = (a - b) & 0xFFFFFFFF
    if diff >= 0x80000000:
        diff -= 0x100000000
    return diff


def parse_mic_packet(data: bytes) -> Optional[Tuple[int, bytes]]:
    """Validate and unpack one 968-byte WMIC UDP packet into (sequence, pcm_bytes)."""
    if len(data) != MIC_PACKET_BYTES:
        return None
    magic, seq = MIC_HEADER_STRUCT.unpack_from(data, 0)
    if magic != MIC_MAGIC:
        return None
    return seq, data[MIC_HEADER_BYTES:]


class AudioJitterBuffer:
    """Thread-safe 10ms-frame jitter buffer with burst tolerance, concealment, and bounded latency."""

    def __init__(
        self,
        target_frames: int = DEFAULT_TARGET_FRAMES,
        max_frames: int = DEFAULT_MAX_FRAMES,
        trim_to_frames: int = DEFAULT_TRIM_TO_FRAMES,
    ):
        self.target_frames = max(2, int(target_frames))
        self.max_frames = max(self.target_frames + 4, int(max_frames))
        self.trim_to_frames = min(self.max_frames - 2, max(self.target_frames, int(trim_to_frames)))
        self._lock = threading.Lock()
        self._frames = {}
        self._play_seq: Optional[int] = None
        self._prefilling = True
        self._missing_streak = 0
        self._last_was_silence = True
        self._last_frame: Optional[bytes] = None
        self._silence = b"\x00" * MIC_FRAME_BYTES

        # Burst detection: if sender delivers packets in ~100ms bursts (e.g. 8-12 packets
        # within <15ms), automatically raise prefill watermark to keep continuous playback.
        self._burst_start_ts = 0.0
        self._burst_count = 0
        self._effective_prefill = self.target_frames

        # Lightweight stats for diagnostics and tests.
        self.received_packets = 0
        self.dropped_late_packets = 0
        self.dropped_overflow_packets = 0
        self.concealed_frames = 0

    def reset(self) -> None:
        with self._lock:
            self._frames.clear()
            self._play_seq = None
            self._prefilling = True
            self._missing_streak = 0
            self._last_was_silence = True
            self._last_frame = None
            self._burst_start_ts = 0.0
            self._burst_count = 0
            self._effective_prefill = self.target_frames

    def push(self, seq: int, pcm_bytes: bytes) -> bool:
        if len(pcm_bytes) != MIC_FRAME_BYTES:
            return False
        seq &= 0xFFFFFFFF
        now = time.monotonic()
        with self._lock:
            self.received_packets += 1

            # Track burstiness to adapt prefill watermark for batched senders without penalizing 10ms senders.
            if now - self._burst_start_ts <= 0.015:
                self._burst_count += 1
            else:
                self._burst_start_ts = now
                self._burst_count = 1
            if self._burst_count >= 7:
                # Sender is batching ~80-110ms per callback; hold at least one batch + 2 frames margin.
                needed = min(self.trim_to_frames, max(self.target_frames, self._burst_count + 1))
                if needed > self._effective_prefill:
                    self._effective_prefill = needed

            if self._play_seq is None:
                self._play_seq = seq
                self._prefilling = True
                self._missing_streak = 0
                self._frames[seq] = pcm_bytes
                return True

            delta = _seq_diff(seq, self._play_seq)
            if delta < 0:
                if delta < -MAX_SEQ_JUMP_FRAMES:
                    # Sender likely restarted a fresh sequence from 0.
                    self._frames.clear()
                    self._play_seq = seq
                    self._prefilling = True
                    self._missing_streak = 0
                    self._frames[seq] = pcm_bytes
                    return True
                self.dropped_late_packets += 1
                return False

            if delta > MAX_SEQ_JUMP_FRAMES:
                # Large forward gap: jump ahead instead of waiting on stale silence.
                self._frames.clear()
                self._play_seq = seq
                self._prefilling = True
                self._missing_streak = 0
                self._frames[seq] = pcm_bytes
                return True

            self._frames[seq] = pcm_bytes

            # Keep buffered latency bounded while allowing normal 100ms Wi-Fi/OS bursts.
            if delta >= self.max_frames or len(self._frames) > self.max_frames:
                keep = max(self._effective_prefill, self.trim_to_frames)
                new_play = (seq - keep + 1) & 0xFFFFFFFF
                if _seq_diff(new_play, self._play_seq) > 0:
                    stale = [k for k in self._frames if _seq_diff(k, new_play) < 0]
                    for k in stale:
                        del self._frames[k]
                        self.dropped_overflow_packets += 1
                    self._play_seq = new_play
                    self._prefilling = False
            return True

    def pop_frame(self) -> bytes:
        """Pop the next 10ms PCM frame (960 bytes) for the audio output callback."""
        with self._lock:
            if self._play_seq is None:
                self._last_was_silence = True
                self._last_frame = None
                return self._silence

            if self._prefilling:
                if len(self._frames) < self._effective_prefill:
                    self._last_was_silence = True
                    return self._silence
                self._prefilling = False

            frame = self._frames.pop(self._play_seq, None)
            self._play_seq = (self._play_seq + 1) & 0xFFFFFFFF

            if frame is not None:
                self._missing_streak = 0
                was_silence = self._last_was_silence
                self._last_was_silence = False
                self._last_frame = frame
                if was_silence and np is not None:
                    # Short 2ms fade-in prevents click/pop when resuming from silence.
                    return self._fade_in(frame)
                return frame

            self.concealed_frames += 1
            self._missing_streak += 1
            was_silence = self._last_was_silence
            prev = self._last_frame
            self._last_was_silence = True
            self._last_frame = None
            if self._missing_streak >= UNDERRUN_RESET_FRAMES:
                self._frames.clear()
                self._play_seq = None
                self._prefilling = True
                self._missing_streak = 0
            if not was_silence and prev is not None and np is not None:
                # Smooth 3ms fade-out on the first missing frame prevents harsh click.
                return self._fade_out_tail(prev)
            return self._silence

    @staticmethod
    def _fade_in(frame: bytes) -> bytes:
        samples = np.frombuffer(frame, dtype=np.int16).astype(np.float32)
        ramp_len = min(96, len(samples))  # 2 ms at 48 kHz
        samples[:ramp_len] *= np.linspace(0.0, 1.0, ramp_len, dtype=np.float32)
        return np.clip(samples, -32768, 32767).astype(np.int16).tobytes()

    @staticmethod
    def _fade_out_tail(prev_frame: bytes) -> bytes:
        prev = np.frombuffer(prev_frame, dtype=np.int16).astype(np.float32)
        out = np.zeros(MIC_FRAME_SAMPLES, dtype=np.float32)
        ramp_len = min(144, len(prev))  # 3 ms gentle decay to zero
        out[:ramp_len] = prev[-ramp_len:] * np.linspace(1.0, 0.0, ramp_len, dtype=np.float32)
        return np.clip(out, -32768, 32767).astype(np.int16).tobytes()


def find_cable_input_device(sd_module=None) -> Optional[Tuple[int, str, int]]:
    """Locate the best output device for 'CABLE Input (VB-Audio Virtual Cable)'.

    Returns (device_index, device_name, max_output_channels) or None.
    Prefers low-latency Windows WASAPI 2ch device over DirectSound/MME or 16ch variants.
    """
    audio = sd if sd_module is None else sd_module
    if audio is None:
        return None
    try:
        devices = audio.query_devices()
        hostapis = audio.query_hostapis()
    except Exception:
        return None

    candidates = []
    for idx, dev in enumerate(devices):
        max_out = int(dev.get("max_output_channels", 0) or 0)
        if max_out <= 0:
            continue
        name = str(dev.get("name", ""))
        upper = name.upper()
        is_cable_input = "CABLE INPUT" in upper
        is_vbaudio_playback = (
            "VB-AUDIO VIRTUAL CABLE" in upper
            and "OUTPUT" not in upper
            and "16CH" not in upper
            and "16 CH" not in upper
        )
        if not (is_cable_input or is_vbaudio_playback):
            continue

        host_idx = dev.get("hostapi", -1)
        host_name = ""
        if isinstance(host_idx, int) and 0 <= host_idx < len(hostapis):
            host_name = str(hostapis[host_idx].get("name", "")).upper()

        if "WASAPI" in host_name:
            host_rank = 0
        elif "DIRECTSOUND" in host_name:
            host_rank = 1
        elif "MME" in host_name:
            host_rank = 2
        else:
            host_rank = 3

        is_16ch = ("16CH" in upper) or ("16 CH" in upper)
        # Rank order: exact "CABLE Input" first, standard 2ch over 16ch, WASAPI first.
        score = (
            0 if is_cable_input else 1,
            1 if is_16ch else 0,
            host_rank,
            idx,
        )
        candidates.append((score, idx, name, max_out))

    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0])
    _, idx, name, max_out = candidates[0]
    return idx, name, max_out


class WirelessMicReceiver:
    """UDP 50003 receiver feeding low-latency PCM audio into VB-CABLE Input."""

    def __init__(
        self,
        udp_port: int = UDP_MIC_PORT,
        log_cb: Optional[Callable[[str], None]] = None,
        allowed_ip_getter: Optional[Callable[[], Optional[str]]] = None,
        dry_run: bool = False,
        sd_module=None,
    ):
        self.udp_port = int(udp_port)
        self._log_cb = log_cb
        self._allowed_ip_getter = allowed_ip_getter
        self.dry_run = bool(dry_run)
        self._sd = sd if sd_module is None else sd_module

        self.jitter = AudioJitterBuffer()
        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._sock: Optional[socket.socket] = None
        self._thread: Optional[threading.Thread] = None
        self._stream = None
        self._stream_channels = MIC_CHANNELS
        self._out_residual = None
        self._active = False
        self._device_index: Optional[int] = None
        self._device_name: str = ""
        self._last_packet_ts = 0.0
        self._last_error = ""

        # Detect initial virtual audio device availability without opening stream yet.
        self.refresh_device()

    def _log(self, msg: str) -> None:
        if self._log_cb is not None:
            try:
                self._log_cb(msg)
            except Exception:
                pass

    def refresh_device(self) -> Optional[Tuple[int, str, int]]:
        found = find_cable_input_device(self._sd)
        with self._lock:
            if found is None:
                self._device_index = None
                self._device_name = ""
            else:
                self._device_index, self._device_name, _ = found
        return found

    def get_status(self, refresh: bool = False) -> dict:
        if refresh and not self._active:
            self.refresh_device()
        with self._lock:
            available = self._device_index is not None and not self.dry_run
            if self.dry_run:
                available = self._device_index is not None
            reason = ""
            message = ""
            if not available:
                if self._sd is None or np is None:
                    reason = "missing_dependency"
                    message = "电脑服务端缺少音频依赖（sounddevice / numpy）"
                else:
                    reason = "no_cable"
                    message = "电脑未检测到 CABLE Input 虚拟声卡，请先安装 VB-CABLE"
            elif self._last_error:
                reason = "audio_error"
                message = self._last_error
            return {
                "available": available,
                "active": self._active,
                "port": self.udp_port,
                "device": self._device_name,
                "sample_rate": MIC_SAMPLE_RATE,
                "channels": MIC_CHANNELS,
                "frame_ms": 10,
                "reason": reason,
                "message": message,
            }

    def start_listener(self) -> None:
        """Bind UDP 50003 and start the independent receiver thread."""
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()

            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 262144)
            except OSError:
                pass
            try:
                sock.bind(("0.0.0.0", self.udp_port))
                sock.settimeout(0.5)
            except OSError:
                try:
                    sock.close()
                except OSError:
                    pass
                raise

            self._sock = sock
            t = threading.Thread(target=self._udp_loop, args=(sock,), name="UDP-Mic", daemon=True)
            t.start()
            self._thread = t

        found = self.refresh_device()
        if found is not None:
            self._log(f"无线麦克风已就绪：UDP {self.udp_port} -> {found[1]}")
        else:
            self._log(f"无线麦克风监听已启动（UDP {self.udp_port}），但未检测到 CABLE Input 虚拟声卡")

    def stop_listener(self) -> None:
        """Stop audio output stream and close UDP 50003 listener."""
        self._stop_event.set()
        self.stop_stream(log=False)

        with self._lock:
            sock = self._sock
            self._sock = None
            thread = self._thread
            self._thread = None

        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass
        if thread is not None:
            thread.join(timeout=1.0)

    def start_stream(self) -> Tuple[bool, dict]:
        """Enable audio playback to CABLE Input when the phone starts streaming."""
        found = self.refresh_device()
        if found is None:
            status = self.get_status(refresh=False)
            self._log("手机请求开启麦克风失败：未检测到 CABLE Input 虚拟声卡")
            return False, status

        dev_idx, dev_name, max_out = found
        with self._lock:
            self._last_error = ""
            if self._active and self._stream is not None:
                return True, self._locked_status()
            self.jitter.reset()
            self._out_residual = None
            if self.dry_run:
                self._active = True
                self._last_packet_ts = time.monotonic()
                return True, self._locked_status()

            if self._sd is None or np is None:
                self._last_error = "缺少 sounddevice 或 numpy 音频依赖"
                return False, self._locked_status()

            stream = None
            opened_channels = MIC_CHANNELS
            last_exc = None
            channel_candidates = [1, 2] if max_out >= 2 else [1]
            for ch in channel_candidates:
                try:
                    stream = self._sd.OutputStream(
                        device=dev_idx,
                        samplerate=MIC_SAMPLE_RATE,
                        channels=ch,
                        dtype="int16",
                        blocksize=MIC_FRAME_SAMPLES,
                        latency="low",
                        callback=self._audio_callback,
                    )
                    stream.start()
                    opened_channels = ch
                    break
                except Exception as exc:
                    last_exc = exc
                    if stream is not None:
                        try:
                            stream.close()
                        except Exception:
                            pass
                        stream = None

            if stream is None:
                self._last_error = f"打开虚拟声卡失败：{last_exc}"
                self._log(f"无线麦克风启动失败：{self._last_error}")
                return False, self._locked_status()

            self._stream = stream
            self._stream_channels = opened_channels
            self._active = True
            self._last_packet_ts = time.monotonic()
            status = self._locked_status()

        self._log(f"无线麦克风已开启：{dev_name}（48kHz / {opened_channels}ch）")
        return True, status

    def stop_stream(self, log: bool = True) -> dict:
        """Stop audio output stream and flush jitter buffer."""
        with self._lock:
            was_active = self._active
            self._active = False
            stream = self._stream
            self._stream = None
            self._out_residual = None
            self.jitter.reset()
            status = self._locked_status()

        if stream is not None:
            try:
                stream.stop()
            except Exception:
                pass
            try:
                stream.close()
            except Exception:
                pass

        if log and was_active:
            self._log("无线麦克风已关闭")
        return status

    def _locked_status(self) -> dict:
        available = self._device_index is not None
        reason = ""
        message = ""
        if not available:
            reason = "no_cable"
            message = "电脑未检测到 CABLE Input 虚拟声卡，请先安装 VB-CABLE"
        elif self._last_error:
            reason = "audio_error"
            message = self._last_error
        return {
            "available": available,
            "active": self._active,
            "port": self.udp_port,
            "device": self._device_name,
            "sample_rate": MIC_SAMPLE_RATE,
            "channels": MIC_CHANNELS,
            "frame_ms": 10,
            "reason": reason,
            "message": message,
        }

    def _audio_callback(self, outdata, frames: int, _time_info, _status) -> None:
        """PortAudio low-latency output callback: fill outdata with Int16 PCM without dropping samples."""
        if not self._active:
            outdata.fill(0)
            return

        if frames == MIC_FRAME_SAMPLES and self._out_residual is None:
            raw = self.jitter.pop_frame()
            mono = np.frombuffer(raw, dtype=np.int16)
        else:
            chunks = []
            needed = frames
            if self._out_residual is not None and len(self._out_residual) > 0:
                take = min(needed, len(self._out_residual))
                chunks.append(self._out_residual[:take])
                self._out_residual = self._out_residual[take:] if take < len(self._out_residual) else None
                needed -= take
            while needed > 0:
                raw = self.jitter.pop_frame()
                arr = np.frombuffer(raw, dtype=np.int16)
                take = min(needed, len(arr))
                chunks.append(arr[:take])
                if take < len(arr):
                    self._out_residual = arr[take:].copy()
                needed -= take
            mono = chunks[0] if len(chunks) == 1 else np.concatenate(chunks)

        if self._stream_channels == 1:
            outdata[:, 0] = mono
        else:
            outdata[:, 0] = mono
            for ch in range(1, self._stream_channels):
                outdata[:, ch] = mono

    def _udp_loop(self, sock: socket.socket) -> None:
        while not self._stop_event.is_set():
            try:
                data, addr = sock.recvfrom(2048)
            except socket.timeout:
                continue
            except OSError:
                break

            if not self._active:
                continue

            if self._allowed_ip_getter is not None:
                allowed_ip = self._allowed_ip_getter()
                if allowed_ip and addr[0] != allowed_ip:
                    continue

            parsed = parse_mic_packet(data)
            if parsed is None:
                continue
            seq, pcm = parsed
            self._last_packet_ts = time.monotonic()
            self.jitter.push(seq, pcm)
