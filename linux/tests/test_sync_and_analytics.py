"""Sync-v1 JSON/WS compatibility + analytics ping tests (Swift schema parity)."""

import json
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from argus_linux.analytics import (
    INSTALL_ID_KEY,
    LAST_PING_MS_KEY,
    OPT_OUT_KEY,
    THROTTLE_MS,
    PingOutcome,
    send_if_due,
)
from argus_linux.models import (
    CpuMetrics,
    DisplayBrightness,
    GpuMetrics,
    MemoryMetrics,
    NetworkThroughput,
    NpuMetrics,
    PairingPayload,
    PortEntry,
    SyncFrame,
    SyncProtocolError,
    SystemSnapshot,
    ThermalReading,
)
from argus_linux.storage import MetricsStore
from argus_linux.sync_server import (
    OP_CLOSE,
    OP_PING,
    OP_PONG,
    OP_TEXT,
    build_handshake_response,
    classify_and_order_ipv4,
    decode_frames,
    encode_close_frame,
    encode_frame,
    encode_ping_frame,
    encode_pong_frame,
    encode_text_frame,
    is_tailscale_ipv4,
    parse_handshake_request,
    websocket_accept_key,
)


# ---------------------------------------------------------------------------
# IPv4 classification
# ---------------------------------------------------------------------------


class IPv4OrderingTests(unittest.TestCase):
    def test_lan_before_tailscale_skipping_loopback_and_link_local(self) -> None:
        interfaces = [
            ("lo", "127.0.0.1"),
            ("tailscale0", "100.88.12.5"),
            ("enp3s0", "192.168.1.42"),
            ("wlan0", "192.168.50.10"),
            ("eth1", "169.254.10.2"),
            ("docker0", "10.0.0.8"),
        ]
        self.assertEqual(
            classify_and_order_ipv4(interfaces),
            ["192.168.1.42", "192.168.50.10", "10.0.0.8", "100.88.12.5"],
        )

    def test_duplicates_removed(self) -> None:
        interfaces = [("enp3s0", "192.168.1.42"), ("wlan0", "192.168.1.42")]
        self.assertEqual(classify_and_order_ipv4(interfaces), ["192.168.1.42"])

    def test_tailscale_cgnat_boundaries(self) -> None:
        self.assertFalse(is_tailscale_ipv4("100.63.255.254"))
        self.assertTrue(is_tailscale_ipv4("100.64.0.1"))
        self.assertTrue(is_tailscale_ipv4("100.127.255.254"))
        self.assertFalse(is_tailscale_ipv4("100.128.0.1"))
        self.assertFalse(is_tailscale_ipv4("192.168.1.1"))
        self.assertFalse(is_tailscale_ipv4("not-an-ip"))


# ---------------------------------------------------------------------------
# RFC 6455 handshake + frames
# ---------------------------------------------------------------------------


class WebSocketTests(unittest.TestCase):
    def test_accept_key_rfc6455_vector(self) -> None:
        self.assertEqual(
            websocket_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=",
        )

    def test_handshake_parse_and_response(self) -> None:
        request = (
            b"GET /argus/v1 HTTP/1.1\r\n"
            b"Host: studio.local:48291\r\n"
            b"Upgrade: websocket\r\n"
            b"Connection: Upgrade\r\n"
            b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
            b"Sec-WebSocket-Version: 13\r\n"
            b"Authorization: Bearer secret-token\r\n"
            b"\r\n"
        )
        path, headers = parse_handshake_request(request)
        self.assertEqual(path, "/argus/v1")
        self.assertEqual(headers["authorization"], "Bearer secret-token")
        self.assertEqual(headers["sec-websocket-key"], "dGhlIHNhbXBsZSBub25jZQ==")

        response = build_handshake_response(websocket_accept_key(headers["sec-websocket-key"]))
        self.assertIn(b"HTTP/1.1 101 Switching Protocols", response)
        self.assertIn(b"Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n", response)
        self.assertTrue(response.endswith(b"\r\n\r\n"))

    def test_unmasked_text_frame_round_trip(self) -> None:
        frame = encode_frame(OP_TEXT, b"Hello")
        self.assertEqual(frame.hex(), "810548656c6c6f")
        frames, consumed = decode_frames(frame)
        self.assertEqual(frames, [(OP_TEXT, b"Hello")])
        self.assertEqual(consumed, len(frame))

    def test_masked_client_frame_rfc6455_vector(self) -> None:
        frame = encode_frame(
            OP_TEXT, b"Hello", mask=True, masking_key=bytes.fromhex("37fa213d")
        )
        self.assertEqual(frame.hex(), "818537fa213d7f9f4d5158")
        frames, _ = decode_frames(frame)
        self.assertEqual(frames, [(OP_TEXT, b"Hello")])

    def test_extended_payload_lengths(self) -> None:
        payload = b"a" * 200  # 16-bit extended length
        frame = encode_frame(OP_TEXT, payload)
        self.assertEqual(frame[1], 126)
        frames, consumed = decode_frames(frame)
        self.assertEqual(frames, [(OP_TEXT, payload)])
        self.assertEqual(consumed, len(frame))

        payload = b"z" * 70_000  # 64-bit extended length
        frame = encode_frame(OP_TEXT, payload)
        self.assertEqual(frame[1], 127)
        frames, _ = decode_frames(frame)
        self.assertEqual(frames, [(OP_TEXT, payload)])

    def test_ping_pong_close_control_frames(self) -> None:
        self.assertEqual(decode_frames(encode_ping_frame(b"hi"))[0], [(OP_PING, b"hi")])
        self.assertEqual(decode_frames(encode_pong_frame(b"hi"))[0], [(OP_PONG, b"hi")])
        frames, _ = decode_frames(encode_close_frame(1000, "bye"))
        self.assertEqual(frames, [(OP_CLOSE, b"\x03\xe8bye")])

    def test_multiple_frames_and_partial_tail(self) -> None:
        first = encode_text_frame("one")
        second = encode_text_frame("two-payload-longer-than-five")
        frames, consumed = decode_frames(first + second)
        self.assertEqual(len(frames), 2)
        self.assertEqual(consumed, len(first) + len(second))

        frames, consumed = decode_frames(first + second[:5])
        self.assertEqual(frames, [(OP_TEXT, b"one")])
        self.assertEqual(consumed, len(first))

        frames, consumed = decode_frames(second[:2])
        self.assertEqual(frames, [])
        self.assertEqual(consumed, 0)

    def test_protocol_violations_raise(self) -> None:
        with self.assertRaises(ValueError):  # RSV bits set without an extension
            decode_frames(b"\xc1\x00")
        with self.assertRaises(ValueError):  # control payload > 125 bytes
            encode_frame(OP_PING, b"x" * 126)


# ---------------------------------------------------------------------------
# Pairing + frames (Swift ArgusShared schema parity)
# ---------------------------------------------------------------------------


class PairingPayloadTests(unittest.TestCase):
    def test_compact_json_matches_swift_encoder(self) -> None:
        payload = PairingPayload(
            hosts=["192.168.1.42", "100.88.12.5"],
            fp="ABCDEF0123456789",
            tok="secret-token",
            perm="ro",
            name="MacBook Air",
        )
        self.assertEqual(
            payload.to_compact_json(),
            '{"fp":"abcdef0123456789","hosts":["192.168.1.42","100.88.12.5"],'
            '"name":"MacBook Air","perm":"ro","port":48291,"tok":"secret-token","v":1}',
        )

    def test_from_json_round_trip(self) -> None:
        payload = PairingPayload(
            hosts=["192.168.1.42"], fp="abcdef0123456789", tok="secret-token"
        )
        self.assertEqual(PairingPayload.from_json(payload.to_compact_json()), payload)

    def test_decode_errors(self) -> None:
        with self.assertRaises(SyncProtocolError):
            PairingPayload.from_json('{"v":2,"hosts":["h"],"fp":"x","tok":"t"}')
        with self.assertRaises(SyncProtocolError):
            PairingPayload.from_json('{"v":1,"hosts":[],"fp":"x","tok":"t"}')
        with self.assertRaises(SyncProtocolError):
            PairingPayload.from_json("not json")
        with self.assertRaises(SyncProtocolError):
            PairingPayload(hosts=["h"], fp="x", tok="t", perm="admin")


def swift_test_snapshot() -> SystemSnapshot:
    return SystemSnapshot(
        timestamp=datetime.fromtimestamp(0, tz=timezone.utc),
        cpu=CpuMetrics(usage_percent=42.5),
        memory=MemoryMetrics(
            total_bytes=34_359_738_368, used_bytes=17_179_869_184, pressure="warning"
        ),
        network=NetworkThroughput(
            bytes_per_second_in=1_048_576, bytes_per_second_out=131_072
        ),
        gpu=GpuMetrics(usage_percent=88.8),
        npu=NpuMetrics(usage_percent=12.3),
        thermal=ThermalReading(sensor="GPU", celsius=65.5),
        brightness=DisplayBrightness(level=0.75),
    )


class SyncFrameTests(unittest.TestCase):
    TS = 1_700_000_000_000

    def test_hello_json_matches_swift_schema(self) -> None:
        frame = SyncFrame.hello(
            platform="linux",
            argus_version="0.1.0",
            host_name="Studio",
            permission="ro",
            ts=self.TS,
        )
        self.assertEqual(
            json.loads(frame.encode()),
            {
                "v": 1,
                "type": "hello",
                "ts": self.TS,
                "platform": "linux",
                "argus_version": "0.1.0",
                "host_name": "Studio",
                "permission": "ro",
            },
        )
        # host_name is omitted when nil (Swift: encodeIfPresent).
        anonymous = SyncFrame.hello(platform="linux", ts=self.TS)
        self.assertNotIn("host_name", json.loads(anonymous.encode()))

    def test_snapshot_json_matches_swift_schema(self) -> None:
        frame = SyncFrame.snapshot(swift_test_snapshot(), ts=0)
        self.assertEqual(
            json.loads(frame.encode())["snapshot"],
            {
                "timestamp": "1970-01-01T00:00:00Z",
                "cpu": {"usagePercent": 42.5},
                "memory": {
                    "totalBytes": 34_359_738_368,
                    "usedBytes": 17_179_869_184,
                    "pressure": "warning",
                },
                "gpu": {"usagePercent": 88.8},
                "npu": {"usagePercent": 12.3},
                "thermal": {"sensor": "GPU", "celsius": 65.5},
                "network": {
                    "bytesPerSecondIn": 1_048_576,
                    "bytesPerSecondOut": 131_072,
                },
                "brightness": {"level": 0.75},
            },
        )

    def test_ports_and_stop_json_match_swift_schema(self) -> None:
        ports_frame = SyncFrame.ports_list(
            [PortEntry(port=3000, transport="tcp", pid=1234, process_name="node",
                       project="web")],
            ts=self.TS,
        )
        payload = json.loads(ports_frame.encode())
        self.assertEqual(payload["type"], "ports_list")
        self.assertEqual(
            payload["ports"],
            [{
                "port": 3000,
                "transport": "tcp",
                "pid": 1234,
                "processName": "node",
                "project": "web",
            }],
        )

        self.assertEqual(
            json.loads(
                SyncFrame.stop_request(1234, 3000, ts=self.TS).encode()
            ),
            {"v": 1, "type": "stop_request", "ts": self.TS, "pid": 1234, "port": 3000},
        )
        # reason is omitted when nil (Swift: encodeIfPresent).
        self.assertEqual(
            json.loads(SyncFrame.stop_result(False, 1234, ts=self.TS).encode()),
            {"v": 1, "type": "stop_result", "ts": self.TS, "ok": False, "pid": 1234},
        )
        self.assertEqual(
            json.loads(
                SyncFrame.stop_result(
                    False, 1234, reason="Read-only pairing", ts=self.TS
                ).encode()
            ),
            {
                "v": 1,
                "type": "stop_result",
                "ts": self.TS,
                "ok": False,
                "pid": 1234,
                "reason": "Read-only pairing",
            },
        )
        self.assertEqual(
            json.loads(SyncFrame.error("forbidden", "Nope", ts=self.TS).encode()),
            {"v": 1, "type": "error", "ts": self.TS, "code": "forbidden",
             "message": "Nope"},
        )

    def test_every_frame_round_trips(self) -> None:
        frames = [
            SyncFrame.hello("linux", "0.1.0", "Studio", "ro", ts=self.TS),
            SyncFrame.snapshot(swift_test_snapshot(), ts=self.TS),
            SyncFrame.ports_list(
                [PortEntry(3000, "tcp", 1234, "node", "web")], ts=self.TS
            ),
            SyncFrame.stop_request(1234, 3000, ts=self.TS),
            SyncFrame.stop_result(False, 1234, "Read-only pairing", ts=self.TS),
            SyncFrame.error("forbidden", "Nope", ts=self.TS),
        ]
        for frame in frames:
            self.assertEqual(SyncFrame.decode(frame.encode()), frame, frame.type)

    def test_decode_errors(self) -> None:
        with self.assertRaises(SyncProtocolError):
            SyncFrame.decode(json.dumps({"v": 2, "type": "hello", "ts": 0}))
        with self.assertRaises(SyncProtocolError):
            SyncFrame.decode(json.dumps({"v": 1, "type": "teleport", "ts": 0}))
        with self.assertRaises(SyncProtocolError):
            SyncFrame.decode("not json")


# ---------------------------------------------------------------------------
# analytics-ping-v1
# ---------------------------------------------------------------------------


class Recorder:
    """Injectable transport: records calls; raises or returns staged outcomes."""

    def __init__(self, *outcomes) -> None:
        self.calls = []
        self._outcomes = list(outcomes)

    def __call__(self, endpoint: str, body: bytes) -> int:
        self.calls.append((endpoint, body))
        outcome = self._outcomes.pop(0) if self._outcomes else 204
        if isinstance(outcome, Exception):
            raise outcome
        return outcome


class AnalyticsTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.store = MetricsStore(Path(self._tmp.name) / "metrics.sqlite")
        self.addCleanup(self.store.close)
        self.now = 1_700_000_000_000

    def test_opt_out_wins_and_mints_nothing(self) -> None:
        self.store.set_config(OPT_OUT_KEY, "true")
        recorder = Recorder()
        outcome = send_if_due(self.store, send=recorder, now_ms=self.now)
        self.assertEqual(outcome, PingOutcome.SKIPPED_OPT_OUT)
        self.assertEqual(recorder.calls, [])
        self.assertIsNone(self.store.get_config(INSTALL_ID_KEY))

    def test_seeds_install_id_and_sends_spec_payload(self) -> None:
        recorder = Recorder(204)
        outcome = send_if_due(self.store, send=recorder, now_ms=self.now)
        self.assertEqual(outcome, PingOutcome.SENT)
        self.assertEqual(len(recorder.calls), 1)

        import uuid

        install_id = self.store.get_config(INSTALL_ID_KEY)
        self.assertEqual(uuid.UUID(install_id).version, 4)
        endpoint, body = recorder.calls[0]
        self.assertEqual(endpoint, "https://ping.argus.app/v1/ping")
        self.assertEqual(
            json.loads(body), {"install_id": install_id, "platform": "linux"}
        )
        self.assertEqual(self.store.get_config(LAST_PING_MS_KEY), str(self.now))

    def test_24h_throttle_window(self) -> None:
        send_if_due(self.store, send=Recorder(204), now_ms=self.now)

        recorder = Recorder(204)
        self.assertEqual(
            send_if_due(self.store, send=recorder, now_ms=self.now + THROTTLE_MS - 1_000),
            PingOutcome.SKIPPED_THROTTLED,
        )
        self.assertEqual(recorder.calls, [])

        self.assertEqual(
            send_if_due(self.store, send=Recorder(204), now_ms=self.now + THROTTLE_MS),
            PingOutcome.SENT,
        )

    def test_clock_jump_backwards_counts_as_not_due(self) -> None:
        self.store.set_config(LAST_PING_MS_KEY, str(self.now + 3_600_000))
        self.assertEqual(
            send_if_due(self.store, send=Recorder(204), now_ms=self.now),
            PingOutcome.SKIPPED_THROTTLED,
        )

    def test_one_immediate_retry_then_success(self) -> None:
        recorder = Recorder(ConnectionError("first try fails"), 200)
        self.assertEqual(
            send_if_due(self.store, send=recorder, now_ms=self.now), PingOutcome.SENT
        )
        self.assertEqual(len(recorder.calls), 2)

    def test_double_failure_never_raises_and_does_not_advance_throttle(self) -> None:
        recorder = Recorder(ConnectionError("down"), ConnectionError("still down"))
        self.assertEqual(
            send_if_due(self.store, send=recorder, now_ms=self.now), PingOutcome.FAILED
        )
        self.assertEqual(len(recorder.calls), 2)
        self.assertIsNone(self.store.get_config(LAST_PING_MS_KEY))

    def test_no_endpoint_still_seeds_install_id(self) -> None:
        self.assertEqual(
            send_if_due(self.store, endpoint=None, now_ms=self.now),
            PingOutcome.SKIPPED_NO_ENDPOINT,
        )
        self.assertIsNotNone(self.store.get_config(INSTALL_ID_KEY))

    def test_invalid_stored_install_id_is_re_minted(self) -> None:
        self.store.set_config(INSTALL_ID_KEY, "not-a-uuid")
        recorder = Recorder(204)
        self.assertEqual(
            send_if_due(self.store, send=recorder, now_ms=self.now), PingOutcome.SENT
        )
        body = json.loads(recorder.calls[0][1])
        self.assertNotEqual(body["install_id"], "not-a-uuid")
        self.assertEqual(self.store.get_config(INSTALL_ID_KEY), body["install_id"])


if __name__ == "__main__":
    unittest.main()
