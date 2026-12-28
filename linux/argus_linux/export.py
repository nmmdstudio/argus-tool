"""CSV / JSON export matching ``shared/specs/export-v1.md`` and the Swift exporter.

Column names, ordering, units, and timestamp formats are byte-compatible with
``ArgusCore``'s ``MetricsExporter`` so analysis scripts work unchanged on
files from macOS, Windows, and Linux.
"""
from __future__ import annotations

import json
from datetime import datetime, timezone
from typing import Iterable, List

from argus_linux.models import SystemSnapshot, isoformat_utc

#: CSV column order — identical to MetricsExporter.csvColumns / export-v1.md §4.
CSV_COLUMNS = [
    "timestamp",
    "cpu_usage_percent",
    "memory_used_bytes",
    "memory_total_bytes",
    "memory_pressure",
    "gpu_usage_percent",
    "npu_usage_percent",
    "thermal_celsius",
    "net_down_bytes_per_sec",
    "net_up_bytes_per_sec",
    "display_brightness",
]


def _format_float(value: float) -> str:
    """Shortest round-trip decimal, matching Swift's Double interpolation."""
    return repr(float(value))


def _csv_escape(field: str) -> str:
    if any(character in field for character in (",", '"', "\n")):
        return '"' + field.replace('"', '""') + '"'
    return field


def export_csv(snapshots: Iterable[SystemSnapshot]) -> str:
    """RFC 4180 CSV: header row first, UTC ISO-8601 timestamps, ``None`` → empty cell."""
    lines = [",".join(CSV_COLUMNS)]
    for snapshot in snapshots:
        fields = [
            isoformat_utc(snapshot.timestamp),
            _format_float(snapshot.cpu.usage_percent),
            str(int(snapshot.memory.used_bytes)),
            str(int(snapshot.memory.total_bytes)),
            snapshot.memory.pressure,
            _format_float(snapshot.gpu.usage_percent) if snapshot.gpu is not None else "",
            _format_float(snapshot.npu.usage_percent) if snapshot.npu is not None else "",
            _format_float(snapshot.thermal.celsius) if snapshot.thermal is not None else "",
            str(int(snapshot.network.bytes_per_second_in)),
            str(int(snapshot.network.bytes_per_second_out)),
            _format_float(snapshot.brightness.level) if snapshot.brightness is not None else "",
        ]
        lines.append(",".join(_csv_escape(field) for field in fields))
    return "\n".join(lines) + "\n"


def export_envelope_json(
    snapshots: List[SystemSnapshot],
    tier: str,
    window_start: datetime,
    window_end: datetime,
    platform: str = "linux",
    argus_version: str = "0.1.0",
) -> str:
    """The export-v1 §5 envelope (same keys as the Swift implementation)."""
    envelope = {
        "spec": "argus-export",
        "version": 1,
        "generated_at": isoformat_utc(datetime.now(timezone.utc)),
        "tier": str(tier),
        "window": {
            "start": isoformat_utc(window_start),
            "end": isoformat_utc(window_end),
        },
        "host": {
            "platform": platform,
            "argus_version": argus_version,
        },
        "samples": [snapshot.to_json_dict() for snapshot in snapshots],
    }
    return json.dumps(envelope, sort_keys=True, separators=(",", ":"))


def _compact_utc(value: datetime) -> str:
    if value.tzinfo is None:
        value = value.replace(tzinfo=timezone.utc)
    return value.astimezone(timezone.utc).strftime("%Y%m%dT%H%M%SZ")


def suggested_filename(tier: str, file_extension: str, start: datetime, end: datetime) -> str:
    """``argus_<tier>_<start>_<end>.<ext>`` — colon-free UTC, export-v1 §4."""
    extension = file_extension
    while extension.startswith("."):
        extension = extension[1:]
    return f"argus_{tier}_{_compact_utc(start)}_{_compact_utc(end)}.{extension}"
