"""Unit tests for wireless microphone UDP framing, jitter buffer, device selection, and TCP control."""
import json
from pathlib import Path
import socket
import struct
import sys
import threading
import time
import unittest
from unittest.mock import Mock

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "server"))
import mic_receiver as mr
import mouse_server as ms


def make_packet(seq: int, sample_value: int = 1000) -> bytes:
    pcm = struct.pack("<h", sample_value) * mr.MIC_FRAME_SAMPLES
    return mr.MIC_HEADER_STRUCT.pack(mr.MIC_MAGIC, seq & 0xFFFFFFFF) + pcm


class MicPacketAndJitterTests(unittest.TestCase):
    def test_packet_format_constants_and_parsing(self):
        self.assertEqual(mr.MIC_SAMPLE_RATE, 48000)
        self.assertEqual(mr.MIC_CHANNELS, 1)
        self.assertEqual(mr.MIC_FRAME_SAMPLES, 480)
        self.assertEqual(mr.MIC_FRAME_BYTES, 960)
        self.assertEqual(mr.MIC_HEADER_BYTES, 8)
        self.assertEqual(mr.MIC_PACKET_BYTES, 968)

        pkt = make_packet(42, 1234)
        self.assertEqual(len(pkt), 968)
        parsed = mr.parse_mic_packet(pkt)
        self.assertIsNotNone(parsed)
        seq, pcm = parsed
        self.assertEqual(seq, 42)
        self.assertEqual(len(pcm), 960)
        self.assertEqual(struct.unpack_from("<h", pcm, 0)[0], 1234)

        self.assertIsNone(mr.parse_mic_packet(b"BAD!" + pkt[4:]))
        self.assertIsNone(mr.parse_mic_packet(pkt[:-2]))

    def test_jitter_buffer_prefill_drop_concealment_and_bounded_latency(self):
        jb = mr.AudioJitterBuffer(target_frames=4, max_frames=8)

        # Prefill until 4 frames arrive (40 ms).
        for seq in range(3):
            jb.push(seq, make_packet(seq, 500 + seq)[8:])
            self.assertEqual(jb.pop_frame(), b"\x00" * mr.MIC_FRAME_BYTES)

        jb.push(3, make_packet(3, 503)[8:])
        first = jb.pop_frame()
        # First non-silent frame has fade-in applied, tail sample equals 500.
        first_samples = np.frombuffer(first, dtype=np.int16)
        self.assertEqual(int(first_samples[-1]), 500)
        self.assertEqual(int(first_samples[0]), 0)

        # Next frame is sequence 1 (no fade-in needed).
        second = jb.pop_frame()
        self.assertEqual(int(np.frombuffer(second, dtype=np.int16)[0]), 501)

        # Push seq 5 skipping seq 4 -> consume seq 2, seq 3, then seq 4 concealed with smooth fade-out, then seq 5.
        jb.push(5, make_packet(5, 505)[8:])
        self.assertEqual(int(np.frombuffer(jb.pop_frame(), dtype=np.int16)[0]), 502)
        self.assertEqual(int(np.frombuffer(jb.pop_frame(), dtype=np.int16)[0]), 503)
        concealed = np.frombuffer(jb.pop_frame(), dtype=np.int16)  # seq 4 missing
        self.assertEqual(int(concealed[-1]), 0)
        self.assertEqual(jb.concealed_frames, 1)
        resumed = jb.pop_frame()  # seq 5 resumes with fade-in
        self.assertEqual(int(np.frombuffer(resumed, dtype=np.int16)[-1]), 505)

        # Late packet (seq 4 after play_seq passed 5) is dropped.
        self.assertFalse(jb.push(4, make_packet(4, 504)[8:]))
        self.assertEqual(jb.dropped_late_packets, 1)

        # Burst of 12 frames caps latency without accumulating unbounded delay (<= max_frames).
        for seq in range(6, 18):
            jb.push(seq, make_packet(seq, 1000 + seq)[8:])
        self.assertGreater(jb.dropped_overflow_packets, 0)
        popped = jb.pop_frame()
        self.assertGreaterEqual(int(np.frombuffer(popped, dtype=np.int16)[-1]), 1010)

    def test_100ms_batched_sender_does_not_stutter_or_overflow(self):
        jb = mr.AudioJitterBuffer()
        seq = 0
        played = []
        # Simulate 5 consecutive 100ms batches (10 frames per burst) with 10x 10ms pops between bursts.
        for _batch in range(5):
            for _ in range(10):
                jb.push(seq, make_packet(seq, 2000 + seq)[8:])
                seq += 1
            for _ in range(10):
                arr = np.frombuffer(jb.pop_frame(), dtype=np.int16)
                played.append(int(arr[-1]))
        self.assertEqual(jb.dropped_overflow_packets, 0)
        # After initial prefill, all remaining frames should be continuous non-zero audio.
        non_zero = [v for v in played if v != 0]
        self.assertGreaterEqual(len(non_zero), 38)
        self.assertEqual(non_zero, list(range(non_zero[0], non_zero[0] + len(non_zero))))

    def test_sequence_wraparound_and_sender_restart(self):
        jb = mr.AudioJitterBuffer(target_frames=2, max_frames=6)
        base = 0xFFFFFFFE
        for offset in range(4):
            seq = (base + offset) & 0xFFFFFFFF
            jb.push(seq, make_packet(seq, 200 + offset)[8:])
        out = [int(np.frombuffer(jb.pop_frame(), dtype=np.int16)[-1]) for _ in range(4)]
        self.assertEqual(out, [200, 201, 202, 203])

        # Sender restarts from seq 0 after high sequence number.
        jb.push(100, make_packet(100, 777)[8:])
        jb.push(101, make_packet(101, 778)[8:])
        self.assertEqual(int(np.frombuffer(jb.pop_frame(), dtype=np.int16)[-1]), 777)


class CableDeviceSelectionTests(unittest.TestCase):
    def test_prefers_wasapi_standard_cable_input(self):
        fake_sd = Mock()
        fake_sd.query_hostapis.return_value = [
            {"name": "MME"},
            {"name": "Windows DirectSound"},
            {"name": "Windows WASAPI"},
        ]
        fake_sd.query_devices.return_value = [
            {"name": "CABLE Output (VB-Audio Virtual Cable)", "max_output_channels": 0, "hostapi": 2},
            {"name": "CABLE Input (VB-Audio Virtual Cable)", "max_output_channels": 16, "hostapi": 0},
            {"name": "CABLE In 16ch (VB-Audio Virtual Cable)", "max_output_channels": 16, "hostapi": 2},
            {"name": "CABLE Input (VB-Audio Virtual Cable)", "max_output_channels": 2, "hostapi": 2},
        ]
        found = mr.find_cable_input_device(fake_sd)
        self.assertEqual(found, (3, "CABLE Input (VB-Audio Virtual Cable)", 2))

    def test_returns_none_when_missing(self):
        fake_sd = Mock()
        fake_sd.query_hostapis.return_value = [{"name": "Windows WASAPI"}]
        fake_sd.query_devices.return_value = [
            {"name": "Speakers (Realtek Audio)", "max_output_channels": 2, "hostapi": 0},
        ]
        self.assertIsNone(mr.find_cable_input_device(fake_sd))


class ServerMicControlTests(unittest.TestCase):
    def _start_server(self, fake_sd):
        server = ms.WifiMouseServer(dry_run=True, enable_ble=False, udp_mic_port=0)
        server.mic = mr.WirelessMicReceiver(
            udp_port=0,
            log_cb=server._log,
            allowed_ip_getter=lambda: server.connected_client_ip,
            dry_run=True,
            sd_module=fake_sd,
        )
        client, peer = socket.socketpair()
        client.settimeout(4)
        reader = client.makefile("rb")
        server.active_tcp_conn = peer
        thread = threading.Thread(
            target=server._handle_tcp_client,
            args=(peer, ("127.0.0.1", 12345)),
            daemon=True,
        )
        thread.start()
        return server, client, reader, thread

    def test_missing_cable_reports_clear_reason(self):
        fake_sd = Mock()
        fake_sd.query_hostapis.return_value = [{"name": "Windows WASAPI"}]
        fake_sd.query_devices.return_value = []

        server, client, reader, thread = self._start_server(fake_sd)
        try:
            welcome = json.loads(reader.readline())
            self.assertEqual(welcome["cmd"], "welcome")
            self.assertTrue(welcome["mic_v1"])
            self.assertFalse(welcome["mic_available"])

            client.sendall(b'{"cmd":"mic_start"}\n')
            resp = json.loads(reader.readline())
            self.assertEqual(resp["cmd"], "mic_status")
            self.assertFalse(resp["ok"])
            self.assertFalse(resp["available"])
            self.assertFalse(resp["active"])
            self.assertEqual(resp["reason"], "no_cable")
        finally:
            reader.close()
            client.close()
            thread.join(2)
            server.stop()

    def test_start_stop_and_udp_loopback(self):
        fake_sd = Mock()
        fake_sd.query_hostapis.return_value = [{"name": "Windows WASAPI"}]
        fake_sd.query_devices.return_value = [
            {"name": "CABLE Input (VB-Audio Virtual Cable)", "max_output_channels": 2, "hostapi": 0},
        ]

        server, client, reader, thread = self._start_server(fake_sd)
        try:
            server.mic.start_listener()
            bound_port = server.mic._sock.getsockname()[1]

            welcome = json.loads(reader.readline())
            self.assertTrue(welcome["mic_available"])
            self.assertEqual(welcome["mic_device"], "CABLE Input (VB-Audio Virtual Cable)")

            client.sendall(b'{"cmd":"mic_start"}\n')
            started = json.loads(reader.readline())
            self.assertTrue(started["ok"])
            self.assertTrue(started["active"])

            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                for seq in range(5):
                    udp.sendto(make_packet(seq, 321 + seq), ("127.0.0.1", bound_port))
                deadline = time.monotonic() + 2.0
                while server.mic.jitter.received_packets < 5 and time.monotonic() < deadline:
                    time.sleep(0.01)
                self.assertEqual(server.mic.jitter.received_packets, 5)
            finally:
                udp.close()

            client.sendall(b'{"cmd":"mic_stop"}\n')
            stopped = json.loads(reader.readline())
            self.assertTrue(stopped["ok"])
            self.assertFalse(stopped["active"])
        finally:
            reader.close()
            client.close()
            thread.join(2)
            server.stop()


if __name__ == "__main__":
    unittest.main()
