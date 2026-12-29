"""Containers module — Docker/OrbStack/Podman over Engine API unix sockets (Milestone 10, ADR-0007).

Pure-stdlib mirror of ``ContainersModule.swift`` (macOS): the same
``/containers/json?all=1`` parsing (leading-``/`` name strip, 12-char short
ID, state mapping, port mapping, epoch-``Created``), the same 8-byte
multiplexed log header stripping, and the same socket candidate order.
``UnixSocketHTTPClient`` speaks HTTP/1.1 over ``socket.AF_UNIX`` with
``Content-Length`` and ``Transfer-Encoding: chunked`` handling and short
timeouts. Parsers never raise on malformed input (ADR-0006
injectable-fixture discipline); the HTTP client surfaces transport failures
as plain ``OSError``/``ValueError``.
"""
from __future__ import annotations

import json
import os
import socket
from dataclasses import dataclass
from typing import List, Optional, Tuple

RUNTIME_DOCKER = "Docker"
RUNTIME_ORBSTACK = "OrbStack"
RUNTIME_PODMAN = "Podman"

# -- value types ---------------------------------------------------------------


@dataclass(frozen=True)
class ContainerPortMapping:
    """One published container port (Engine API ``Ports[]`` entry)."""

    host_port: Optional[int]  # None when the port is not published
    container_port: int
    transport: str  # "tcp" / "udp"


@dataclass(frozen=True)
class ContainerSummary:
    """One container, as listed by ``/containers/json?all=1``.

    Mirrors Swift ``ContainerSummary``; ``state`` keeps the Engine API wire
    string verbatim ("running", "paused", ...) so the UI layer maps states,
    and ``cpu_percent``/``memory_bytes`` stay ``None`` until the stats
    enrichment pass.
    """

    id: str  # 12-char short ID
    full_id: str
    name: str  # leading "/" stripped
    image: str
    runtime: str
    state: str
    status_text: str
    ports: Tuple[ContainerPortMapping, ...] = ()
    created_at: Optional[float] = None  # epoch seconds
    cpu_percent: Optional[float] = None
    memory_bytes: Optional[int] = None


# -- parsers -------------------------------------------------------------------


def parse_containers_json(payload: object, runtime: str) -> List[ContainerSummary]:
    """Engine API ``/containers/json?all=1`` -> summaries.

    Accepts raw bytes or an already-decoded list. Malformed input yields an
    empty list — a bad payload never crashes a sample; entries without an
    ``Id`` are skipped.
    """
    if isinstance(payload, (bytes, bytearray)):
        try:
            payload = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return []
    if not isinstance(payload, list):
        return []

    summaries: List[ContainerSummary] = []
    for entry in payload:
        if not isinstance(entry, dict):
            continue
        full_id = str(entry.get("Id") or "")
        if not full_id:
            continue
        names = entry.get("Names")
        raw_name = str(names[0]) if isinstance(names, list) and names else full_id
        name = raw_name[1:] if raw_name.startswith("/") else raw_name

        ports: List[ContainerPortMapping] = []
        for port in entry.get("Ports") or []:
            if not isinstance(port, dict):
                continue
            container_port = _optional_int(port.get("PrivatePort"))
            if container_port is None:
                continue
            ports.append(
                ContainerPortMapping(
                    host_port=_optional_int(port.get("PublicPort")),
                    container_port=container_port,
                    transport=str(port.get("Type") or "tcp"),
                )
            )

        summaries.append(
            ContainerSummary(
                id=full_id[:12],
                full_id=full_id,
                name=name,
                image=str(entry.get("Image") or ""),
                runtime=str(runtime),
                state=str(entry.get("State") or "unknown"),
                status_text=str(entry.get("Status") or ""),
                ports=tuple(ports),
                created_at=_optional_float(entry.get("Created")),
            )
        )
    return summaries


def strip_docker_log_headers(data: bytes) -> str:
    """Docker multiplexed stream headers -> concatenated UTF-8 payload.

    Non-TTY logs arrive as ``[streamType, 0, 0, 0, sizeBE32]`` frames; TTY
    logs arrive as raw bytes. Anything that fails framing (short buffer,
    non-zero pad bytes, frame size beyond the buffer) falls back to the plain
    UTF-8 decoding of the whole input — same rule as the Swift side.
    """
    view = bytes(data)
    pieces: List[str] = []
    offset = 0
    while offset < len(view):
        if len(view) - offset < 8:
            return view.decode("utf-8", errors="replace")
        stream_type = view[offset]
        size = int.from_bytes(view[offset + 4 : offset + 8], "big")
        if (
            stream_type not in (0, 1, 2)
            or view[offset + 1]
            or view[offset + 2]
            or view[offset + 3]
            or size > 1_000_000
            or offset + 8 + size > len(view)
        ):
            return view.decode("utf-8", errors="replace")
        pieces.append(view[offset + 8 : offset + 8 + size].decode("utf-8", errors="replace"))
        offset += 8 + size
    return "".join(pieces)


def default_socket_candidates() -> List[Tuple[str, str]]:
    """Candidate sockets in discovery order (Swift parity, Linux-flavoured).

    OrbStack's rootless socket first (shared with the macOS host), then
    system Docker, then rootless Docker, then Podman's machine socket.
    """
    home = os.path.expanduser("~")
    return [
        (RUNTIME_ORBSTACK, os.path.join(home, ".orbstack", "run", "docker.sock")),
        (RUNTIME_DOCKER, "/var/run/docker.sock"),
        (RUNTIME_DOCKER, os.path.join(home, ".docker", "run", "docker.sock")),
        (
            RUNTIME_PODMAN,
            os.path.join(home, ".local", "share", "containers", "podman", "machine", "podman.sock"),
        ),
    ]


# -- Engine API HTTP client ------------------------------------------------------


class UnixSocketHTTPClient:
    """Minimal HTTP/1.1 client over a unix socket — Engine API calls only.

    ``request`` returns ``(body_bytes, status)`` so callers decide what
    "reachable" means, exactly like the Swift ``ContainerEngineClient``
    seam. Uses ``Connection: close`` with short timeouts so a hung engine
    never stalls the sampling loop.
    """

    def __init__(self, timeout: float = 2.0):
        self.timeout = float(timeout)

    def request(self, method: str, path: str, socket_path: str) -> Tuple[bytes, int]:
        head = (
            "%s %s HTTP/1.1\r\n" % (method, path)
            + "Host: docker\r\n"
            + "Accept: */*\r\n"
            + "Connection: close\r\n"
            + "Content-Length: 0\r\n"
            + "\r\n"
        ).encode("utf-8")

        chunks: List[bytes] = []
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(self.timeout)
            sock.connect(socket_path)
            sock.sendall(head)
            while True:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                chunks.append(chunk)
        return self._parse_response(b"".join(chunks))

    @staticmethod
    def _parse_response(data: bytes) -> Tuple[bytes, int]:
        header_end = data.find(b"\r\n\r\n")
        if header_end < 0:
            raise ValueError("malformed HTTP response: no header terminator")
        header_text = data[:header_end].decode("utf-8", errors="replace")
        lines = header_text.split("\r\n")
        status_parts = lines[0].split()
        if len(status_parts) < 2 or not status_parts[0].startswith("HTTP/"):
            raise ValueError("malformed HTTP status line: %r" % (lines[0],))
        try:
            status = int(status_parts[1])
        except ValueError:
            raise ValueError("malformed HTTP status code: %r" % (status_parts[1],))

        content_length: Optional[int] = None
        chunked = False
        for line in lines[1:]:
            lower = line.lower()
            if lower.startswith("content-length:"):
                try:
                    content_length = int(lower[len("content-length:") :].strip())
                except ValueError:
                    content_length = None
            elif lower.startswith("transfer-encoding:") and "chunked" in lower:
                chunked = True

        body = data[header_end + 4 :]
        if chunked:
            body = UnixSocketHTTPClient._decode_chunked(body)
        elif content_length is not None:
            if len(body) < content_length:
                raise ValueError("truncated HTTP body")
            body = body[:content_length]
        return body, status

    @staticmethod
    def _decode_chunked(data: bytes) -> bytes:
        out: List[bytes] = []
        offset = 0
        while True:
            line_end = data.find(b"\r\n", offset)
            if line_end < 0:
                raise ValueError("truncated chunk header")
            token = data[offset:line_end].split(b";")[0].strip()
            try:
                size = int(token, 16)
            except ValueError:
                raise ValueError("malformed chunk size: %r" % (token,))
            offset = line_end + 2
            if size == 0:
                return b"".join(out)  # trailers after the last chunk are ignored
            if size < 0 or offset + size > len(data):
                raise ValueError("truncated chunk body")
            out.append(data[offset : offset + size])
            offset += size + 2  # chunk + trailing CRLF


# -- helpers ---------------------------------------------------------------------


def _optional_int(value: object) -> Optional[int]:
    if value is None or isinstance(value, bool):
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _optional_float(value: object) -> Optional[float]:
    if value is None or isinstance(value, bool):
        return None
    try:
        return float(value)
    except (TypeError, ValueError):
        return None
