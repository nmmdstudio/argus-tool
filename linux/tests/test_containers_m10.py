"""Milestone 10 containers module tests (ADR-0007): Engine API parsing,
multiplexed-log header stripping, socket candidates, and the pure-stdlib
``UnixSocketHTTPClient`` — the parsers over injected fixtures and the HTTP
client against a real in-process ``AF_UNIX`` server, so everything runs
offline on any POSIX host (ADR-0006 injectable-fixture discipline).
"""

import json
import os
import socket
import tempfile
import threading
import unittest
import uuid
from typing import List, Tuple

from argus_linux.modules.containers import (
    RUNTIME_DOCKER,
    RUNTIME_ORBSTACK,
    RUNTIME_PODMAN,
    ContainerPortMapping,
    ContainerSummary,
    UnixSocketHTTPClient,
    default_socket_candidates,
    parse_containers_json,
    strip_docker_log_headers,
)

FIXTURE = [
    {
        "Id": "8f0b4b3c9d0e1a2b3c4d5e6f7a8b9c0d1e2f3a4b",
        "Names": ["/nginx-dev"],
        "Image": "nginx:1.27",
        "State": "running",
        "Status": "Up 2 hours",
        "Ports": [
            {"IP": "0.0.0.0", "PrivatePort": 80, "PublicPort": 8080, "Type": "tcp"},
            {"PrivatePort": 443, "Type": "tcp"},
        ],
        "Created": 1735689600,
    },
    {
        "Id": "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0",
        "Names": ["/worker-1"],
        "Image": "redis:7",
        "State": "exited",
        "Status": "Exited (0) 3 hours ago",
        "Ports": [],
        "Created": 1735678800,
    },
]


def framed(stream_type: int, text: str) -> bytes:
    """One Docker multiplexed frame: [type, 0, 0, 0, sizeBE32] + payload."""
    payload = text.encode("utf-8")
    return bytes([stream_type, 0, 0, 0]) + len(payload).to_bytes(4, "big") + payload


class ParseContainersJsonTests(unittest.TestCase):
    """Engine API listing -> ContainerSummary list."""

    def test_maps_engine_fields(self):
        containers = parse_containers_json(FIXTURE, runtime=RUNTIME_DOCKER)
        self.assertEqual(len(containers), 2)

        nginx = containers[0]
        self.assertEqual(nginx.id, "8f0b4b3c9d0e")  # 12-char short ID
        self.assertEqual(nginx.full_id, FIXTURE[0]["Id"])
        self.assertEqual(nginx.name, "nginx-dev")  # leading "/" stripped
        self.assertEqual(nginx.image, "nginx:1.27")
        self.assertEqual(nginx.runtime, RUNTIME_DOCKER)
        self.assertEqual(nginx.state, "running")
        self.assertEqual(nginx.status_text, "Up 2 hours")
        self.assertEqual(nginx.created_at, 1735689600.0)
        self.assertEqual(
            nginx.ports,
            (
                ContainerPortMapping(host_port=8080, container_port=80, transport="tcp"),
                ContainerPortMapping(host_port=None, container_port=443, transport="tcp"),
            ),
        )
        self.assertIsNone(nginx.cpu_percent)
        self.assertIsNone(nginx.memory_bytes)

        worker = containers[1]
        self.assertEqual(worker.state, "exited")
        self.assertEqual(worker.name, "worker-1")
        self.assertEqual(worker.ports, ())

    def test_accepts_raw_bytes(self):
        containers = parse_containers_json(
            json.dumps(FIXTURE).encode("utf-8"), runtime=RUNTIME_ORBSTACK
        )
        self.assertEqual(len(containers), 2)
        self.assertEqual(containers[0].runtime, RUNTIME_ORBSTACK)

    def test_tolerates_odd_wire_shapes(self):
        payload = [
            {
                "Id": "feed0000000000000000000000000000000000000",
                "State": "removing",  # unmapped state stays verbatim
                "Ports": [{"Type": "udp"}],  # no PrivatePort -> skipped
                "Created": 1735689600.5,
            }
        ]
        containers = parse_containers_json(payload, runtime=RUNTIME_PODMAN)
        self.assertEqual(len(containers), 1)
        odd = containers[0]
        self.assertEqual(odd.id, "feed00000000")
        self.assertEqual(odd.name, "feed0000000000000000000000000000000000000")  # no Names -> full ID
        self.assertEqual(odd.state, "removing")
        self.assertEqual(odd.image, "")
        self.assertEqual(odd.ports, ())
        self.assertEqual(odd.created_at, 1735689600.5)

    def test_malformed_payloads_yield_empty_lists(self):
        self.assertEqual(parse_containers_json(b"not json", runtime=RUNTIME_DOCKER), [])
        self.assertEqual(parse_containers_json({"not": "a list"}, runtime=RUNTIME_DOCKER), [])
        self.assertEqual(parse_containers_json([42, None, {"nope": 1}], runtime=RUNTIME_DOCKER), [])
        self.assertEqual(parse_containers_json([], runtime=RUNTIME_DOCKER), [])


class StripDockerLogHeadersTests(unittest.TestCase):
    """Multiplexed frame stripping with the TTY fallback."""

    def test_demultiplexes_frames(self):
        data = framed(1, "line one\n") + framed(2, "line two\n") + framed(1, "")
        self.assertEqual(strip_docker_log_headers(data), "line one\nline two\n")

    def test_falls_back_for_tty_logs(self):
        plain = b"plain tty log\nno frames here\n"
        self.assertEqual(strip_docker_log_headers(plain), "plain tty log\nno frames here\n")

    def test_falls_back_when_framing_is_invalid(self):
        # Frame claims 5 payload bytes but only 3 remain.
        truncated = bytes([1, 0, 0, 0, 0, 0, 0, 5]) + b"abc"
        self.assertEqual(
            strip_docker_log_headers(truncated),
            truncated.decode("utf-8", errors="replace"),
        )
        # Header pad bytes must be zero.
        padded = bytes([1, 9, 0, 0, 0, 0, 0, 2]) + b"hi"
        self.assertEqual(
            strip_docker_log_headers(padded),
            padded.decode("utf-8", errors="replace"),
        )
        # Sub-8-byte buffers cannot hold a frame.
        self.assertEqual(strip_docker_log_headers(b"\x01\x00\x00"), "\x01\x00\x00")

    def test_empty_input(self):
        self.assertEqual(strip_docker_log_headers(b""), "")


class DefaultSocketCandidatesTests(unittest.TestCase):
    """Discovery order mirrors the Swift module."""

    def test_covers_all_runtimes_in_order(self):
        candidates = default_socket_candidates()
        self.assertEqual(
            [runtime for runtime, _ in candidates],
            [RUNTIME_ORBSTACK, RUNTIME_DOCKER, RUNTIME_DOCKER, RUNTIME_PODMAN],
        )
        self.assertTrue(candidates[0][1].endswith(".orbstack/run/docker.sock"))
        self.assertEqual(candidates[1][1], "/var/run/docker.sock")
        self.assertTrue(candidates[2][1].endswith(".docker/run/docker.sock"))
        self.assertTrue(candidates[3][1].endswith("podman/machine/podman.sock"))


class UnixSocketHTTPClientTests(unittest.TestCase):
    """The stdlib AF_UNIX HTTP client against a real in-process server."""

    def _serve_once(self, response: bytes) -> Tuple[str, List[bytes]]:
        """Binds a listening AF_UNIX socket; serves exactly one connection.

        Returns ``(socket_path, received)`` where ``received`` gains the raw
        request bytes once the server thread finishes. Cleanup closes the
        server socket, joins the thread, and unlinks the socket file.
        """
        path = os.path.join(
            tempfile.gettempdir(), "argus-containers-%s.sock" % uuid.uuid4().hex
        )
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)
        received: List[bytes] = []

        def serve() -> None:
            conn, _ = server.accept()
            try:
                data = b""
                while b"\r\n\r\n" not in data:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                received.append(data)
                conn.sendall(response)
            finally:
                conn.close()

        thread = threading.Thread(target=serve, daemon=True)
        thread.start()

        def cleanup() -> None:
            thread.join(timeout=5)
            server.close()
            if os.path.exists(path):
                os.unlink(path)

        self.addCleanup(cleanup)
        return path, received

    def test_round_trip_content_length(self):
        path, received = self._serve_once(
            b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
            b"Content-Length: 2\r\nConnection: close\r\n\r\nOK"
        )
        body, status = UnixSocketHTTPClient().request("GET", "/_ping", path)
        self.assertEqual(status, 200)
        self.assertEqual(body, b"OK")
        self.assertTrue(received and received[0].startswith(b"GET /_ping HTTP/1.1\r\n"))
        self.assertIn(b"Host: docker\r\n", received[0])
        self.assertIn(b"Connection: close\r\n", received[0])

    def test_decodes_chunked_responses(self):
        path, received = self._serve_once(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n"
            b"Connection: close\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"
        )
        body, status = UnixSocketHTTPClient().request(
            "POST", "/containers/abc/start", path
        )
        self.assertEqual(status, 200)
        self.assertEqual(body, b"Wikipedia")
        self.assertTrue(received[0].startswith(b"POST /containers/abc/start HTTP/1.1\r\n"))

    def test_missing_socket_raises(self):
        missing = os.path.join(
            tempfile.gettempdir(), "argus-missing-%s.sock" % uuid.uuid4().hex
        )
        with self.assertRaises(OSError):
            UnixSocketHTTPClient().request("GET", "/_ping", missing)

    def test_short_timeouts_are_configurable(self):
        client = UnixSocketHTTPClient(timeout=0.5)
        self.assertEqual(client.timeout, 0.5)


if __name__ == "__main__":
    unittest.main()
