"""Canonical data models for Argus Linux (sync-protocol-v1 + export-v1).

JSON keys intentionally mirror the Swift ``ArgusShared`` Codable schema so a
Linux host and a macOS/iOS viewer interoperate without translation:

* ``SystemSnapshot``/``PortEntry`` → ``macos/Packages/ArgusCore/Sources/ArgusShared/Models/SystemSnapshot.swift``
* ``PairingPayload``/``SyncFrame`` → ``macos/Packages/ArgusCore/Sources/ArgusShared/Sync/SyncProtocol.swift``

Timestamps are ISO-8601 UTC at seconds precision with a ``Z`` suffix,
matching Swift's ``.iso8601`` date coding strategy.
"""
from __future__ import annotations

import json
import time
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional

PROTOCOL_VERSION = 1
DEFAULT_PORT = 48291
WEBSOCKET_PATH = "/argus/v1"
ARGUS_VERSION = "0.1.0"

#: Closed vocabularies pinned by shared/specs/sync-protocol-v1.md.
PRESSURE_STATES = ("nominal", "warning", "critical")
PERMISSIONS = ("ro", "rw")
TRANSPORTS = ("tcp", "udp")


class SyncProtocolError(ValueError):
    """Malformed or unsupported sync-v1 payload (Swift: ``SyncProtocolError``)."""

    def __init__(self, code: str, detail: str = "") -> None:
        super().__init__(f"{code}: {detail}" if detail else code)
        self.code = code
        self.detail = detail


# ---------------------------------------------------------------------------
# Time helpers (Swift .iso8601 parity: seconds precision, UTC, "Z" suffix)
# ---------------------------------------------------------------------------


def isoformat_utc(value: datetime) -> str:
    if value.tzinfo is None:
        value = value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso8601(text: str) -> datetime:
    """Parse ISO-8601 (tolerates ``Z``, fractional seconds, bare dates-as-UTC)."""
    raw = text.strip()
    if raw.endswith(("Z", "z")):
        raw = raw[:-1] + "+00:00"
    parsed = datetime.fromisoformat(raw)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def now_ms() -> int:
    return int(time.time() * 1000)


# ---------------------------------------------------------------------------
# Metric models (Swift SystemSnapshot.swift)
# ---------------------------------------------------------------------------


@dataclass
class CpuMetrics:
    usage_percent: float

    def to_json_dict(self) -> Dict[str, Any]:
        return {"usagePercent": float(self.usage_percent)}

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "CpuMetrics":
        return cls(usage_percent=float(data["usagePercent"]))


@dataclass
class MemoryMetrics:
    total_bytes: int
    used_bytes: int
    pressure: str  # "nominal" | "warning" | "critical"

    def __post_init__(self) -> None:
        if self.pressure not in PRESSURE_STATES:
            raise SyncProtocolError("invalid_pressure", self.pressure)

    def to_json_dict(self) -> Dict[str, Any]:
        return {
            "totalBytes": int(self.total_bytes),
            "usedBytes": int(self.used_bytes),
            "pressure": self.pressure,
        }

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "MemoryMetrics":
        return cls(
            total_bytes=int(data["totalBytes"]),
            used_bytes=int(data["usedBytes"]),
            pressure=str(data["pressure"]),
        )


@dataclass
class GpuMetrics:
    usage_percent: float

    def to_json_dict(self) -> Dict[str, Any]:
        return {"usagePercent": float(self.usage_percent)}

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "GpuMetrics":
        return cls(usage_percent=float(data["usagePercent"]))


@dataclass
class NpuMetrics:
    usage_percent: float

    def to_json_dict(self) -> Dict[str, Any]:
        return {"usagePercent": float(self.usage_percent)}

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "NpuMetrics":
        return cls(usage_percent=float(data["usagePercent"]))


@dataclass
class ThermalReading:
    sensor: str
    celsius: float

    def to_json_dict(self) -> Dict[str, Any]:
        return {"sensor": self.sensor, "celsius": float(self.celsius)}

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "ThermalReading":
        return cls(sensor=str(data["sensor"]), celsius=float(data["celsius"]))


@dataclass
class NetworkThroughput:
    bytes_per_second_in: int
    bytes_per_second_out: int

    def to_json_dict(self) -> Dict[str, Any]:
        return {
            "bytesPerSecondIn": int(self.bytes_per_second_in),
            "bytesPerSecondOut": int(self.bytes_per_second_out),
        }

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "NetworkThroughput":
        return cls(
            bytes_per_second_in=int(data["bytesPerSecondIn"]),
            bytes_per_second_out=int(data["bytesPerSecondOut"]),
        )


@dataclass
class DisplayBrightness:
    level: float  # 0.0 ... 1.0

    def to_json_dict(self) -> Dict[str, Any]:
        return {"level": float(self.level)}

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "DisplayBrightness":
        return cls(level=float(data["level"]))


@dataclass
class SystemSnapshot:
    """One point-in-time reading of every metric Argus tracks."""

    timestamp: datetime
    cpu: CpuMetrics
    memory: MemoryMetrics
    network: NetworkThroughput
    gpu: Optional[GpuMetrics] = None
    npu: Optional[NpuMetrics] = None
    thermal: Optional[ThermalReading] = None
    brightness: Optional[DisplayBrightness] = None

    def to_json_dict(self) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "timestamp": isoformat_utc(self.timestamp),
            "cpu": self.cpu.to_json_dict(),
            "memory": self.memory.to_json_dict(),
            "network": self.network.to_json_dict(),
        }
        # Unsampled optionals are omitted, never JSON null (export-v1 §3):
        # the Swift encoder is synthesized Codable (encodeIfPresent), so the
        # wire contract has no explicit null keys for these metrics.
        if self.gpu is not None:
            payload["gpu"] = self.gpu.to_json_dict()
        if self.npu is not None:
            payload["npu"] = self.npu.to_json_dict()
        if self.thermal is not None:
            payload["thermal"] = self.thermal.to_json_dict()
        if self.brightness is not None:
            payload["brightness"] = self.brightness.to_json_dict()
        return payload

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "SystemSnapshot":
        return cls(
            timestamp=parse_iso8601(str(data["timestamp"])),
            cpu=CpuMetrics.from_json_dict(data["cpu"]),
            memory=MemoryMetrics.from_json_dict(data["memory"]),
            network=NetworkThroughput.from_json_dict(data["network"]),
            gpu=GpuMetrics.from_json_dict(data["gpu"]) if data.get("gpu") else None,
            npu=NpuMetrics.from_json_dict(data["npu"]) if data.get("npu") else None,
            thermal=(
                ThermalReading.from_json_dict(data["thermal"]) if data.get("thermal") else None
            ),
            brightness=(
                DisplayBrightness.from_json_dict(data["brightness"])
                if data.get("brightness")
                else None
            ),
        )


@dataclass
class PortEntry:
    """One listening TCP/UDP socket mapped to its owning process and project."""

    port: int
    transport: str  # "tcp" | "udp"
    pid: int
    process_name: str
    project: Optional[str] = None  # resolved from CWD (ADR-0004)

    def __post_init__(self) -> None:
        if self.transport not in TRANSPORTS:
            raise SyncProtocolError("invalid_transport", self.transport)

    def to_json_dict(self) -> Dict[str, Any]:
        return {
            "port": int(self.port),
            "transport": self.transport,
            "pid": int(self.pid),
            "processName": self.process_name,
            "project": self.project,
        }

    @classmethod
    def from_json_dict(cls, data: Dict[str, Any]) -> "PortEntry":
        return cls(
            port=int(data["port"]),
            transport=str(data["transport"]),
            pid=int(data["pid"]),
            process_name=str(data["processName"]),
            project=data.get("project"),
        )


@dataclass
class OutdatedPackage:
    """One outdated package reported by pacman/apt (Linux package checkers)."""

    name: str
    installed_version: str
    current_version: str
    manager: str  # "pacman" | "apt"


# ---------------------------------------------------------------------------
# Pairing (sync-protocol-v1 §4 — mirrors Swift PairingPayload)
# ---------------------------------------------------------------------------


@dataclass
class PairingPayload:
    hosts: List[str]
    fp: str  # SHA-256 hex fingerprint of the host's pinned certificate
    tok: str  # opaque bearer token
    v: int = PROTOCOL_VERSION
    port: int = DEFAULT_PORT
    perm: str = "ro"
    name: Optional[str] = None

    def __post_init__(self) -> None:
        self.fp = self.fp.strip().lower()
        if self.perm not in PERMISSIONS:
            raise SyncProtocolError("invalid_permission", self.perm)

    def to_compact_json(self) -> str:
        """Compact, sorted JSON for the QR code (Swift: encodeCompactJSON)."""
        payload = {
            "v": self.v,
            "hosts": self.hosts,
            "port": int(self.port),
            "fp": self.fp,
            "tok": self.tok,
            "perm": self.perm,
            "name": self.name,
        }
        return json.dumps(payload, sort_keys=True, separators=(",", ":"))

    @classmethod
    def from_json(cls, json_string: str) -> "PairingPayload":
        raw = (json_string or "").strip()
        try:
            data = json.loads(raw)
        except ValueError as exc:
            raise SyncProtocolError("invalid_encoding", str(exc)) from exc
        if not isinstance(data, dict):
            raise SyncProtocolError("invalid_encoding", "expected a JSON object")
        if data.get("v") != PROTOCOL_VERSION:
            raise SyncProtocolError("unsupported_version", str(data.get("v")))
        hosts = data.get("hosts")
        if not isinstance(hosts, list) or not hosts:
            raise SyncProtocolError("missing_hosts")
        name = data.get("name")
        return cls(
            hosts=[str(host) for host in hosts],
            fp=str(data.get("fp", "")),
            tok=str(data.get("tok", "")),
            v=int(data["v"]),
            port=int(data.get("port", DEFAULT_PORT)),
            perm=str(data.get("perm", "ro")),
            name=str(name) if name is not None else None,
        )


# ---------------------------------------------------------------------------
# Frames (sync-protocol-v1 §6 — mirrors Swift SyncFrame)
# ---------------------------------------------------------------------------

FRAME_TYPES = ("hello", "snapshot", "ports_list", "stop_request", "stop_result", "error")


@dataclass
class SyncFrame:
    """Flat JSON envelope; ``type`` is the discriminator, ``ts`` epoch millis."""

    type: str
    ts: Optional[int] = None
    platform: Optional[str] = None
    argus_version: Optional[str] = None
    host_name: Optional[str] = None
    permission: Optional[str] = None
    snapshot: Optional[SystemSnapshot] = None
    ports: Optional[List[PortEntry]] = None
    pid: Optional[int] = None
    port: Optional[int] = None
    ok: Optional[bool] = None
    reason: Optional[str] = None
    code: Optional[str] = None
    message: Optional[str] = None

    def __post_init__(self) -> None:
        if self.type not in FRAME_TYPES:
            raise SyncProtocolError("unknown_frame_type", self.type)
        if self.permission is not None and self.permission not in PERMISSIONS:
            raise SyncProtocolError("invalid_permission", self.permission)

    # -- constructors -------------------------------------------------------

    @classmethod
    def hello(
        cls,
        platform: str,
        argus_version: str = ARGUS_VERSION,
        host_name: Optional[str] = None,
        permission: str = "ro",
        ts: Optional[int] = None,
    ) -> "SyncFrame":
        return cls(
            type="hello",
            ts=ts,
            platform=platform,
            argus_version=argus_version,
            host_name=host_name,
            permission=permission,
        )

    @classmethod
    def snapshot(cls, snapshot: SystemSnapshot, ts: Optional[int] = None) -> "SyncFrame":
        return cls(type="snapshot", ts=ts, snapshot=snapshot)

    @classmethod
    def ports_list(cls, ports: List[PortEntry], ts: Optional[int] = None) -> "SyncFrame":
        return cls(type="ports_list", ts=ts, ports=list(ports))

    @classmethod
    def stop_request(cls, pid: int, port: int, ts: Optional[int] = None) -> "SyncFrame":
        return cls(type="stop_request", ts=ts, pid=int(pid), port=int(port))

    @classmethod
    def stop_result(
        cls, ok: bool, pid: int, reason: Optional[str] = None, ts: Optional[int] = None
    ) -> "SyncFrame":
        return cls(type="stop_result", ts=ts, ok=bool(ok), pid=int(pid), reason=reason)

    @classmethod
    def error(cls, code: str, message: str, ts: Optional[int] = None) -> "SyncFrame":
        return cls(type="error", ts=ts, code=code, message=message)

    # -- codec ---------------------------------------------------------------

    def to_json_dict(self) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "v": PROTOCOL_VERSION,
            "type": self.type,
            "ts": int(self.ts if self.ts is not None else now_ms()),
        }

        if self.type == "hello":
            payload["platform"] = self.platform or ""
            payload["argus_version"] = self.argus_version or ""
            if self.host_name is not None:  # Swift: encodeIfPresent
                payload["host_name"] = self.host_name
            payload["permission"] = self.permission or "ro"

        elif self.type == "snapshot":
            if self.snapshot is None:
                raise SyncProtocolError("missing_field", "snapshot")
            payload["snapshot"] = self.snapshot.to_json_dict()

        elif self.type == "ports_list":
            if self.ports is None:
                raise SyncProtocolError("missing_field", "ports")
            payload["ports"] = [entry.to_json_dict() for entry in self.ports]

        elif self.type == "stop_request":
            if self.pid is None or self.port is None:
                raise SyncProtocolError("missing_field", "pid/port")
            payload["pid"] = int(self.pid)
            payload["port"] = int(self.port)

        elif self.type == "stop_result":
            if self.ok is None or self.pid is None:
                raise SyncProtocolError("missing_field", "ok/pid")
            payload["ok"] = bool(self.ok)
            payload["pid"] = int(self.pid)
            if self.reason is not None:  # Swift: encodeIfPresent
                payload["reason"] = self.reason

        elif self.type == "error":
            payload["code"] = self.code or ""
            payload["message"] = self.message or ""

        return payload

    def encode(self) -> str:
        return json.dumps(self.to_json_dict(), sort_keys=True, separators=(",", ":"))

    @classmethod
    def decode(cls, text: str) -> "SyncFrame":
        raw = (text or "").strip()
        try:
            data = json.loads(raw)
        except ValueError as exc:
            raise SyncProtocolError("invalid_encoding", str(exc)) from exc
        if not isinstance(data, dict):
            raise SyncProtocolError("invalid_encoding", "expected a JSON object")
        if data.get("v") != PROTOCOL_VERSION:
            raise SyncProtocolError("unsupported_version", str(data.get("v")))
        frame_type = str(data.get("type", ""))
        if frame_type not in FRAME_TYPES:
            raise SyncProtocolError("unknown_frame_type", frame_type)

        ts = data.get("ts")
        ts_int = int(ts) if isinstance(ts, int) else None

        if frame_type == "hello":
            return cls.hello(
                platform=str(data.get("platform", "")),
                argus_version=str(data.get("argus_version", "")),
                host_name=data.get("host_name"),
                permission=str(data.get("permission", "ro")),
                ts=ts_int,
            )
        if frame_type == "snapshot":
            if not isinstance(data.get("snapshot"), dict):
                raise SyncProtocolError("missing_field", "snapshot")
            return cls.snapshot(SystemSnapshot.from_json_dict(data["snapshot"]), ts=ts_int)
        if frame_type == "ports_list":
            entries = data.get("ports")
            if not isinstance(entries, list):
                raise SyncProtocolError("missing_field", "ports")
            return cls.ports_list([PortEntry.from_json_dict(e) for e in entries], ts=ts_int)
        if frame_type == "stop_request":
            if "pid" not in data or "port" not in data:
                raise SyncProtocolError("missing_field", "pid/port")
            return cls.stop_request(int(data["pid"]), int(data["port"]), ts=ts_int)
        if frame_type == "stop_result":
            if "ok" not in data or "pid" not in data:
                raise SyncProtocolError("missing_field", "ok/pid")
            return cls.stop_result(
                bool(data["ok"]), int(data["pid"]), reason=data.get("reason"), ts=ts_int
            )
        return cls.error(str(data.get("code", "")), str(data.get("message", "")), ts=ts_int)
