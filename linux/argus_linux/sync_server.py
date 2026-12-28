"""Host Mode sync server — `wss://<host>:48291/argus/v1` (sync-protocol-v1).

Pure-stdlib pieces, all fixture-testable: IPv4 classification/ordering, an
RFC 6455 WebSocket handshake + frame codec, and an RSA 2048 self-signed TLS
identity generated via ``/usr/bin/openssl`` (SHA-256 DER fingerprint). The
``HostSyncServer`` itself composes them over ``asyncio`` + ``ssl`` and mirrors
the Swift ``HostSyncServer``: bearer-token auth, ``hello`` on connect,
``snapshot``/``ports_list`` broadcasts, read-only enforcement of
``stop_request``, and ``rotate_token()``.
"""
from __future__ import annotations

import asyncio
import base64
import hashlib
import hmac
import os
import secrets
import socket
import ssl
import struct
import subprocess
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from argus_linux.models import (
    ARGUS_VERSION,
    DEFAULT_PORT,
    PROTOCOL_VERSION,
    WEBSOCKET_PATH,
    PairingPayload,
    PortEntry,
    SyncFrame,
    SystemSnapshot,
)
from argus_linux.ports import list_ports, terminate_process

OPENSSL = "/usr/bin/openssl"

# ---------------------------------------------------------------------------
# IPv4 classification (Swift NetworkAddressDetector semantics, Linux-adapted:
# the first private-LAN interface in input order plays the primary role that
# macOS assigns to "en0")
# ---------------------------------------------------------------------------


def _ipv4_octets(address: str) -> Optional[List[int]]:
    parts = address.split(".")
    if len(parts) != 4:
        return None
    try:
        octets = [int(part) for part in parts]
    except ValueError:
        return None
    if any(octet < 0 or octet > 255 for octet in octets):
        return None
    return octets


def is_tailscale_ipv4(address: str) -> bool:
    """Tailscale's CGNAT range 100.64.0.0/10 (second octet 64–127)."""
    octets = _ipv4_octets(address)
    return bool(octets) and octets[0] == 100 and 64 <= octets[1] <= 127


def is_private_lan_ipv4(address: str) -> bool:
    octets = _ipv4_octets(address)
    if not octets:
        return False
    if octets[0] == 10:
        return True
    if octets[0] == 192 and octets[1] == 168:
        return True
    if octets[0] == 172 and 16 <= octets[1] <= 31:
        return True
    return False


def classify_and_order_ipv4(interfaces: List[Tuple[str, str]]) -> List[str]:
    """Order candidate host addresses: private LAN first, then Tailscale, then
    anything else routable. Skips loopback (127/8), link-local (169.254/16),
    malformed addresses, and duplicates.
    """
    lan: List[str] = []
    tailscale: List[str] = []
    other_routable: List[str] = []
    seen = set()
    for _, ipv4 in interfaces:
        if ipv4 in seen:
            continue
        octets = _ipv4_octets(ipv4)
        if not octets:
            continue
        seen.add(ipv4)
        if octets[0] == 127 or (octets[0] == 169 and octets[1] == 254):
            continue
        if is_tailscale_ipv4(ipv4):
            tailscale.append(ipv4)
        elif is_private_lan_ipv4(ipv4):
            lan.append(ipv4)
        else:
            other_routable.append(ipv4)
    return lan + tailscale + other_routable


def detect_local_ipv4s() -> List[Tuple[str, str]]:
    """Best-effort local IPv4 discovery without getifaddrs in the stdlib.

    The UDP-connect trick finds the primary routable address (no packets are
    sent); getaddrinfo sweeps the hostname for the rest. Returns (name, ipv4)
    pairs for :func:`classify_and_order_ipv4`.
    """
    candidates: List[Tuple[str, str]] = []
    probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        probe.settimeout(0)
        probe.connect(("10.255.255.255", 1))
        candidates.append(("primary", probe.getsockname()[0]))
    except OSError:
        pass
    finally:
        probe.close()
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            candidates.append(("host", info[4][0]))
    except (socket.gaierror, OSError):
        pass
    return candidates


# ---------------------------------------------------------------------------
# Pure RFC 6455 WebSocket handshake + frame codec
# ---------------------------------------------------------------------------

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

OP_CONTINUATION = 0x0
OP_TEXT = 0x1
OP_BINARY = 0x2
OP_CLOSE = 0x8
OP_PING = 0x9
OP_PONG = 0xA

_MAX_CONTROL_PAYLOAD = 125
_MAX_FRAME_PAYLOAD = 16 * 1024 * 1024


def websocket_accept_key(client_key: str) -> str:
    digest = hashlib.sha1((client_key.strip() + WS_GUID).encode("ascii")).digest()
    return base64.b64encode(digest).decode("ascii")


def parse_handshake_request(data: bytes) -> Tuple[str, Dict[str, str]]:
    """Parse an HTTP/1.1 upgrade request → (path, headers with lowercase names)."""
    header_block = data.split(b"\r\n\r\n", 1)[0]
    lines = header_block.decode("latin-1").split("\r\n")
    if not lines or " " not in lines[0]:
        raise ValueError("malformed HTTP request line")
    request_line = lines[0].split()
    if len(request_line) < 2:
        raise ValueError("malformed HTTP request line")
    headers: Dict[str, str] = {}
    for line in lines[1:]:
        name, separator, value = line.partition(":")
        if separator:
            headers[name.strip().lower()] = value.strip()
    return request_line[1], headers


def build_handshake_response(accept_key: str) -> bytes:
    return (
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Accept: {accept_key}\r\n"
        "\r\n"
    ).encode("ascii")


def _apply_mask(payload: bytes, masking_key: bytes) -> bytes:
    if not masking_key:
        return payload
    key_length = len(masking_key)
    return bytes(
        byte ^ masking_key[index % key_length] for index, byte in enumerate(payload)
    )


def encode_frame(
    opcode: int,
    payload: bytes = b"",
    *,
    mask: bool = False,
    masking_key: Optional[bytes] = None,
    fin: bool = True,
) -> bytes:
    if mask and masking_key is None:
        masking_key = secrets.token_bytes(4)
    if masking_key is not None and len(masking_key) != 4:
        raise ValueError("masking key must be 4 bytes")
    if opcode >= 0x8 and len(payload) > _MAX_CONTROL_PAYLOAD:
        raise ValueError("control frame payload must be <= 125 bytes")
    if len(payload) > _MAX_FRAME_PAYLOAD:
        raise ValueError("frame payload too large")

    first_byte = (0x80 if fin else 0x00) | (opcode & 0x0F)
    mask_bit = 0x80 if (mask or masking_key is not None) else 0x00
    length = len(payload)

    header = bytearray([first_byte])
    if length < 126:
        header.append(mask_bit | length)
    elif length <= 0xFFFF:
        header.append(mask_bit | 126)
        header += struct.pack("!H", length)
    else:
        header.append(mask_bit | 127)
        header += struct.pack("!Q", length)

    if masking_key is not None:
        header += masking_key
        return bytes(header) + _apply_mask(payload, masking_key)
    return bytes(header) + payload


def encode_text_frame(text: str, **kwargs) -> bytes:
    return encode_frame(OP_TEXT, text.encode("utf-8"), **kwargs)


def encode_ping_frame(payload: bytes = b"") -> bytes:
    return encode_frame(OP_PING, payload)


def encode_pong_frame(payload: bytes = b"") -> bytes:
    return encode_frame(OP_PONG, payload)


def encode_close_frame(code: int = 1000, reason: str = "") -> bytes:
    payload = struct.pack("!H", code) + reason.encode("utf-8")[: _MAX_CONTROL_PAYLOAD - 2]
    return encode_frame(OP_CLOSE, payload)


def decode_frames(buffer: bytes) -> Tuple[List[Tuple[int, bytes]], int]:
    """Decode every complete frame in ``buffer`` → ([(opcode, payload)], consumed).

    Handles both masked (client→server) and unmasked frames; raises ValueError
    on protocol violations (RSV bits, bad masking, oversize control frames);
    returns consumed == 0 while more bytes are needed.
    """
    frames: List[Tuple[int, bytes]] = []
    offset = 0
    total = len(buffer)

    while offset < total:
        if total - offset < 2:
            break
        first_byte = buffer[offset]
        second_byte = buffer[offset + 1]

        fin = bool(first_byte & 0x80)
        rsv = first_byte & 0x70
        opcode = first_byte & 0x0F
        if rsv:
            raise ValueError("RSV bits set without negotiated extension")
        if opcode not in (
            OP_CONTINUATION,
            OP_TEXT,
            OP_BINARY,
            OP_CLOSE,
            OP_PING,
            OP_PONG,
        ):
            raise ValueError(f"unknown opcode {opcode:#x}")
        if opcode >= 0x8 and not fin:
            raise ValueError("fragmented control frame")

        masked = bool(second_byte & 0x80)
        length = second_byte & 0x7F
        cursor = offset + 2

        if length == 126:
            if total - cursor < 2:
                break
            length = struct.unpack("!H", buffer[cursor : cursor + 2])[0]
            cursor += 2
        elif length == 127:
            if total - cursor < 8:
                break
            (length,) = struct.unpack("!Q", buffer[cursor : cursor + 8])
            cursor += 8
            if length > _MAX_FRAME_PAYLOAD:
                raise ValueError("frame payload too large")

        if length > _MAX_FRAME_PAYLOAD:
            raise ValueError("frame payload too large")
        if opcode >= 0x8 and length > _MAX_CONTROL_PAYLOAD:
            raise ValueError("control frame payload must be <= 125 bytes")

        masking_key = b""
        if masked:
            if total - cursor < 4:
                break
            masking_key = buffer[cursor : cursor + 4]
            cursor += 4

        if total - cursor < length:
            break

        payload = buffer[cursor : cursor + length]
        if masked:
            payload = _apply_mask(payload, masking_key)
        frames.append((opcode, payload))
        offset = cursor + length

    return frames, offset


# ---------------------------------------------------------------------------
# TLS identity + bearer token (files under the storage directory)
# ---------------------------------------------------------------------------


def default_storage_dir() -> Path:
    state_home = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
    return Path(state_home) / "argus"


def load_or_create_identity(storage_dir: Path) -> Tuple[Path, Path, str]:
    """RSA 2048 self-signed cert/key via /usr/bin/openssl; returns (cert, key, sha256 hex)."""
    storage_dir = Path(storage_dir)
    storage_dir.mkdir(parents=True, exist_ok=True)
    cert_path = storage_dir / "host-cert.pem"
    key_path = storage_dir / "host-key.pem"

    if not (cert_path.exists() and key_path.exists()):
        subprocess.run(
            [
                OPENSSL,
                "req",
                "-x509",
                "-newkey",
                "rsa:2048",
                "-nodes",
                "-keyout",
                str(key_path),
                "-out",
                str(cert_path),
                "-days",
                "3650",
                "-subj",
                "/CN=argus-host",
            ],
            check=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    os.chmod(key_path, 0o600)

    der = subprocess.run(
        [OPENSSL, "x509", "-in", str(cert_path), "-outform", "der"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    ).stdout
    fingerprint = hashlib.sha256(der).hexdigest()
    return cert_path, key_path, fingerprint


def generate_token() -> str:
    """32 random bytes → unpadded base64url (same shape as the Swift token)."""
    return base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii").rstrip("=")


def load_or_create_token(storage_dir: Path) -> str:
    storage_dir = Path(storage_dir)
    storage_dir.mkdir(parents=True, exist_ok=True)
    token_path = storage_dir / "host-token"
    try:
        existing = token_path.read_text().strip()
        if len(existing) >= 32:
            return existing
    except OSError:
        pass
    token = generate_token()
    fd = os.open(str(token_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(token)
    return token


def _write_token(storage_dir: Path, token: str) -> None:
    storage_dir = Path(storage_dir)
    storage_dir.mkdir(parents=True, exist_ok=True)
    token_path = storage_dir / "host-token"
    fd = os.open(str(token_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as handle:
        handle.write(token)


def _authorized(headers: Dict[str, str], expected_token: str) -> bool:
    """Constant-time ``Authorization: Bearer <tok>`` check."""
    provided = headers.get("authorization", "")
    if not provided.startswith("Bearer "):
        return False
    supplied = provided[len("Bearer "):].strip()
    return hmac.compare_digest(supplied.encode("utf-8"), expected_token.encode("utf-8"))


# ---------------------------------------------------------------------------
# HostSyncServer
# ---------------------------------------------------------------------------


class HostSyncServer:
    """TLS WebSocket host serving sync-v1 frames (read-only by default)."""

    def __init__(
        self,
        port: int = DEFAULT_PORT,
        storage_dir: Optional[Path] = None,
        host_display_name: Optional[str] = None,
        proc_root: Path = Path("/proc"),
        allow_remote_stop: bool = False,
    ) -> None:
        self._requested_port = int(port)
        self._storage_dir = Path(storage_dir) if storage_dir else default_storage_dir()
        self._host_name = host_display_name or socket.gethostname()
        self._proc_root = Path(proc_root)
        self._allow_remote_stop = allow_remote_stop

        self._server: Optional[asyncio.AbstractServer] = None
        self._clients: Dict[int, asyncio.StreamWriter] = {}
        self._actual_port = 0
        self._fingerprint = ""
        self._token = ""
        self._candidate_hosts: List[str] = []

        # Stop signalling usable from other threads (the GTK UI calls
        # request_stop() while the server runs on its own asyncio loop).
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._stop_event: Optional[asyncio.Event] = None
        self._stop_requested = False

    # -- introspection -------------------------------------------------------

    @property
    def is_running(self) -> bool:
        return self._server is not None

    @property
    def listening_port(self) -> int:
        return self._actual_port or self._requested_port

    @property
    def connected_client_count(self) -> int:
        return len(self._clients)

    @property
    def permission(self) -> str:
        return "rw" if self._allow_remote_stop else "ro"

    def set_allow_remote_stop(self, allowed: bool) -> None:
        self._allow_remote_stop = allowed

    # -- lifecycle -----------------------------------------------------------

    async def start(self, candidate_hosts_override: Optional[List[str]] = None) -> None:
        if self._server is not None:
            return
        cert_path, key_path, fingerprint = load_or_create_identity(self._storage_dir)
        self._token = load_or_create_token(self._storage_dir)
        self._fingerprint = fingerprint
        self._candidate_hosts = candidate_hosts_override or classify_and_order_ipv4(
            detect_local_ipv4s()
        )

        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(str(cert_path), str(key_path))

        self._server = await asyncio.start_server(
            self._handle_client,
            host="0.0.0.0",
            port=self._requested_port or 0,
            ssl=context,
        )
        sockets = self._server.sockets or []
        self._actual_port = sockets[0].getsockname()[1] if sockets else self._requested_port

    async def stop(self) -> None:
        for writer in list(self._clients.values()):
            writer.close()
        self._clients.clear()
        if self._server is not None:
            self._server.close()
            await self._server.wait_closed()
            self._server = None
        self._actual_port = 0

    async def wait_for_stop(self) -> None:
        """Run until :meth:`request_stop`, then stop the listener cleanly."""
        self._loop = asyncio.get_running_loop()
        self._stop_event = asyncio.Event()
        if self._stop_requested:
            self._stop_event.set()
        await self._stop_event.wait()
        await self.stop()

    def request_stop(self) -> None:
        """Thread-safe stop request — safe from outside the server's event loop."""
        self._stop_requested = True
        loop, event = self._loop, self._stop_event
        if loop is not None and event is not None and loop.is_running():
            loop.call_soon_threadsafe(event.set)

    def rotate_token(self) -> PairingPayload:
        """Fresh bearer token (revokes paired viewers on next connect)."""
        self._token = generate_token()
        _write_token(self._storage_dir, self._token)
        for writer in list(self._clients.values()):
            writer.close()
        self._clients.clear()
        return self.pairing_payload()

    # -- pairing & broadcast ---------------------------------------------------

    def pairing_payload(self, hosts: Optional[List[str]] = None) -> PairingPayload:
        candidate = hosts or self._candidate_hosts or classify_and_order_ipv4(
            detect_local_ipv4s()
        )
        return PairingPayload(
            hosts=candidate or ["127.0.0.1"],
            fp=self._fingerprint,
            tok=self._token,
            v=PROTOCOL_VERSION,
            port=self.listening_port,
            perm=self.permission,
            name=self._host_name,
        )

    async def broadcast_snapshot(self, snapshot: SystemSnapshot) -> None:
        await self._broadcast(SyncFrame.snapshot(snapshot))

    async def broadcast_ports(self, ports: List[PortEntry]) -> None:
        await self._broadcast(SyncFrame.ports_list(ports))

    async def _broadcast(self, frame: SyncFrame) -> None:
        if not self._clients:
            return
        data = encode_text_frame(frame.encode())
        for writer in list(self._clients.values()):
            try:
                writer.write(data)
                await writer.drain()
            except (ConnectionError, OSError, ssl.SSLError):
                self._clients.pop(id(writer), None)

    # -- per-connection handling -------------------------------------------------

    async def _handle_client(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        peer = writer.get_extra_info("peername")
        try:
            request = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=10)
        except (asyncio.IncompleteReadError, asyncio.TimeoutError, ConnectionError, OSError):
            writer.close()
            return

        try:
            path, headers = parse_handshake_request(request)
        except ValueError:
            writer.close()
            return

        if (
            path != WEBSOCKET_PATH
            or headers.get("upgrade", "").lower() != "websocket"
            or "sec-websocket-key" not in headers
            or not _authorized(headers, self._token)
        ):
            writer.write(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
            await writer.drain()
            writer.close()
            return

        writer.write(build_handshake_response(websocket_accept_key(headers["sec-websocket-key"])))
        await writer.drain()
        self._clients[id(writer)] = writer

        await self._send(
            writer,
            SyncFrame.hello(
                platform="linux",
                argus_version=ARGUS_VERSION,
                host_name=self._host_name,
                permission=self.permission,
            ),
        )
        await self._receive_loop(reader, writer)
        self._clients.pop(id(writer), None)
        try:
            writer.close()
        except OSError:
            pass

    async def _send(self, writer: asyncio.StreamWriter, frame: SyncFrame) -> None:
        try:
            writer.write(encode_text_frame(frame.encode()))
            await writer.drain()
        except (ConnectionError, OSError, ssl.SSLError):
            self._clients.pop(id(writer), None)

    async def _receive_loop(
        self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        buffer = b""
        while True:
            try:
                chunk = await reader.read(4096)
            except (ConnectionError, OSError, ssl.SSLError):
                return
            if not chunk:
                return
            buffer += chunk
            try:
                frames, consumed = decode_frames(buffer)
            except ValueError:
                return  # protocol violation — drop the connection
            buffer = buffer[consumed:]
            for opcode, payload in frames:
                if opcode == OP_CLOSE:
                    try:
                        writer.write(encode_close_frame(1000))
                        await writer.drain()
                    except (ConnectionError, OSError):
                        pass
                    return
                if opcode == OP_PING:
                    try:
                        writer.write(encode_pong_frame(payload))
                        await writer.drain()
                    except (ConnectionError, OSError):
                        return
                    continue
                if opcode != OP_TEXT:
                    continue
                try:
                    frame = SyncFrame.decode(payload.decode("utf-8"))
                except ValueError:
                    continue
                if frame.type == "stop_request" and frame.pid is not None:
                    await self._handle_stop_request(writer, frame.pid)

    async def _handle_stop_request(self, writer: asyncio.StreamWriter, pid: int) -> None:
        if not self._allow_remote_stop:
            await self._send(
                writer, SyncFrame.stop_result(ok=False, pid=pid, reason="Read-only pairing")
            )
            return
        try:
            ports = list_ports(self._proc_root)
        except OSError:
            ports = []
        matching_name = next(
            (entry.process_name for entry in ports if entry.pid == pid), f"pid-{pid}"
        )
        try:
            terminate_process(pid, matching_name, allow_confirmed_system=False)
            await self._send(writer, SyncFrame.stop_result(ok=True, pid=pid))
        except PermissionError as error:
            await self._send(
                writer, SyncFrame.stop_result(ok=False, pid=pid, reason=str(error))
            )
        except OSError as error:
            await self._send(
                writer, SyncFrame.stop_result(ok=False, pid=pid, reason=str(error))
            )
