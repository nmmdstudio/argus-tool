"""Argus Linux — pure-native system monitor and developer toolkit (ADR-0006).

The whole core is Python stdlib only; the GTK4/libadwaita UI lives in
``argus_linux.ui`` behind an optional PyGObject import. Contracts are the
shared ``shared/`` specs (v1.sql, export-v1, sync-protocol-v1, analytics-ping-v1)
and the JSON schema mirrors the Swift ``ArgusShared`` models exactly.
"""

from argus_linux.models import (
    ARGUS_VERSION,
    DEFAULT_PORT,
    PROTOCOL_VERSION,
    WEBSOCKET_PATH,
    CpuMetrics,
    DisplayBrightness,
    GpuMetrics,
    MemoryMetrics,
    NetworkThroughput,
    NpuMetrics,
    OutdatedPackage,
    PairingPayload,
    PortEntry,
    SyncFrame,
    SyncProtocolError,
    SystemSnapshot,
    ThermalReading,
)

__version__ = "0.1.0"

__all__ = [
    "ARGUS_VERSION",
    "DEFAULT_PORT",
    "PROTOCOL_VERSION",
    "WEBSOCKET_PATH",
    "CpuMetrics",
    "DisplayBrightness",
    "GpuMetrics",
    "MemoryMetrics",
    "NetworkThroughput",
    "NpuMetrics",
    "OutdatedPackage",
    "PairingPayload",
    "PortEntry",
    "SyncFrame",
    "SyncProtocolError",
    "SystemSnapshot",
    "ThermalReading",
    "__version__",
]
