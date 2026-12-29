"""SQLite telemetry store — the exact ``shared/schema/v1.sql`` + ``v2.sql``
schemas on stdlib sqlite3.

Mirrors the Swift ``ArgusCore`` ``MetricsStore`` (ADR-0003) byte-for-byte in
behaviour: WAL mode, single-writer batched inserts, 1m/15m min-avg-max
rollups, 24h raw / 30d rollup retention with incremental vacuum, and the same
``availability_mask`` bits and pressure mappings. v2 adds the workstation
module tables (ADR-0007): ``module_samples`` and ``events`` plus their
queries, applied idempotently on open for both fresh and upgraded databases.
"""
from __future__ import annotations

import os
import sqlite3
import time
import uuid
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import Deque, Dict, List, Optional, Tuple

from argus_linux.models import (
    CpuMetrics,
    DisplayBrightness,
    GpuMetrics,
    MemoryMetrics,
    NetworkThroughput,
    NpuMetrics,
    SystemSnapshot,
    ThermalReading,
)
from argus_linux.modules import (
    ModuleMetricValue,
    ModuleSnapshot,
    WorkstationEvent,
)

# -- availability_mask bits (v1.sql provenance contract) ---------------------
_MASK_CPU = 1 << 0
_MASK_RAM = 1 << 1
_MASK_GPU = 1 << 2
_MASK_NPU = 1 << 3
_MASK_THERMALS = 1 << 4
_MASK_BRIGHTNESS = 1 << 5
_MASK_NETWORK = 1 << 6

# -- pressure <-> mem_pressure_pct (v1.sql) -----------------------------------
_PRESSURE_TO_PCT = {"nominal": 25.0, "warning": 65.0, "critical": 95.0}

WINDOW_MS: Dict[str, int] = {
    "1h": 3_600_000,
    "24h": 86_400_000,
    "7d": 604_800_000,
    "30d": 2_592_000_000,
}

RAW_RETENTION_MS = 86_400_000       # 24h
ROLLUP_RETENTION_MS = 2_592_000_000  # 30d

# Canonical v1 DDL — mirrors shared/schema/v1.sql; keep both in sync.
SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS schema_migrations (
    version           INTEGER PRIMARY KEY,
    name              TEXT    NOT NULL,
    applied_at_millis INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS raw_samples (
    id                  INTEGER PRIMARY KEY,
    ts_millis           INTEGER NOT NULL,
    cpu_total_pct       REAL,
    cpu_user_pct        REAL,
    cpu_system_pct      REAL,
    load_avg_1m         REAL,
    mem_total_bytes     INTEGER NOT NULL,
    mem_used_bytes      INTEGER,
    mem_available_bytes INTEGER,
    swap_used_bytes     INTEGER,
    mem_pressure_pct    REAL,
    gpu_util_pct        REAL,
    npu_util_pct        REAL,
    npu_power_mw        INTEGER,
    cpu_temp_c          REAL,
    gpu_temp_c          REAL,
    thermal_state       TEXT,
    brightness_pct      REAL,
    net_rx_bytes_sec    REAL,
    net_tx_bytes_sec    REAL,
    availability_mask   INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS rollup_1m (
    bucket_start_millis INTEGER PRIMARY KEY,
    sample_count        INTEGER NOT NULL,
    cpu_total_pct_min REAL, cpu_total_pct_avg REAL, cpu_total_pct_max REAL,
    mem_used_bytes_min INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
    gpu_util_pct_min REAL, gpu_util_pct_avg REAL, gpu_util_pct_max REAL,
    npu_util_pct_min REAL, npu_util_pct_avg REAL, npu_util_pct_max REAL,
    cpu_temp_c_min REAL, cpu_temp_c_avg REAL, cpu_temp_c_max REAL,
    net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
    net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
);

CREATE TABLE IF NOT EXISTS rollup_15m (
    bucket_start_millis INTEGER PRIMARY KEY,
    sample_count        INTEGER NOT NULL,
    cpu_total_pct_min REAL, cpu_total_pct_avg REAL, cpu_total_pct_max REAL,
    mem_used_bytes_min INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
    gpu_util_pct_min REAL, gpu_util_pct_avg REAL, gpu_util_pct_max REAL,
    npu_util_pct_min REAL, npu_util_pct_avg REAL, npu_util_pct_max REAL,
    cpu_temp_c_min REAL, cpu_temp_c_avg REAL, cpu_temp_c_max REAL,
    net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
    net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
);

CREATE TABLE IF NOT EXISTS app_config (
    "key"               TEXT PRIMARY KEY,
    value               TEXT NOT NULL,
    updated_at_millis   INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_raw_samples_ts ON raw_samples (ts_millis);
"""

# Canonical v2 DDL — mirrors shared/schema/v2.sql; keep both in sync.
# Additive-only on top of v1: re-running is a no-op (IF NOT EXISTS), so it is
# applied on every open for fresh and upgraded databases alike.
SCHEMA_V2_SQL = """
CREATE TABLE IF NOT EXISTS module_samples (
    id          INTEGER PRIMARY KEY,
    module      TEXT    NOT NULL,
    ts_millis   INTEGER NOT NULL,
    key         TEXT    NOT NULL,
    value_num   REAL,
    value_text  TEXT
);

CREATE INDEX IF NOT EXISTS idx_module_samples_mod_ts ON module_samples (module, ts_millis);

CREATE TABLE IF NOT EXISTS events (
    id          INTEGER PRIMARY KEY,
    ts_millis   INTEGER NOT NULL,
    module      TEXT    NOT NULL,
    kind        TEXT    NOT NULL,
    text        TEXT    NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_events_ts ON events (ts_millis);
"""

_INSERT_RAW_SQL = """
INSERT INTO raw_samples (
    ts_millis,
    cpu_total_pct, cpu_user_pct, cpu_system_pct, load_avg_1m,
    mem_total_bytes, mem_used_bytes, mem_available_bytes, swap_used_bytes, mem_pressure_pct,
    gpu_util_pct, npu_util_pct, npu_power_mw,
    cpu_temp_c, gpu_temp_c, thermal_state,
    brightness_pct,
    net_rx_bytes_sec, net_tx_bytes_sec,
    availability_mask
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
"""

_RAW_SELECT_SQL = """
SELECT
    ts_millis,        -- 0
    cpu_total_pct,    -- 1
    mem_total_bytes,  -- 2
    mem_used_bytes,   -- 3
    mem_pressure_pct, -- 4
    thermal_state,    -- 5
    gpu_util_pct,     -- 6
    npu_util_pct,     -- 7
    cpu_temp_c,       -- 8
    gpu_temp_c,       -- 9
    brightness_pct,   -- 10
    net_rx_bytes_sec, -- 11
    net_tx_bytes_sec  -- 12
FROM raw_samples
WHERE ts_millis >= ? AND ts_millis <= ?
ORDER BY ts_millis ASC
"""

_ROLLUP_1M_SQL = """
INSERT OR REPLACE INTO rollup_1m (
    bucket_start_millis, sample_count,
    cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max,
    mem_used_bytes_min, mem_used_bytes_avg, mem_used_bytes_max,
    gpu_util_pct_min, gpu_util_pct_avg, gpu_util_pct_max,
    npu_util_pct_min, npu_util_pct_avg, npu_util_pct_max,
    cpu_temp_c_min, cpu_temp_c_avg, cpu_temp_c_max,
    net_rx_bytes_sec_min, net_rx_bytes_sec_avg, net_rx_bytes_sec_max,
    net_tx_bytes_sec_min, net_tx_bytes_sec_avg, net_tx_bytes_sec_max
)
SELECT
    (ts_millis / 60000) * 60000,
    COUNT(*),
    MIN(cpu_total_pct), AVG(cpu_total_pct), MAX(cpu_total_pct),
    MIN(mem_used_bytes), AVG(mem_used_bytes), MAX(mem_used_bytes),
    MIN(gpu_util_pct), AVG(gpu_util_pct), MAX(gpu_util_pct),
    MIN(npu_util_pct), AVG(npu_util_pct), MAX(npu_util_pct),
    MIN(cpu_temp_c), AVG(cpu_temp_c), MAX(cpu_temp_c),
    MIN(net_rx_bytes_sec), AVG(net_rx_bytes_sec), MAX(net_rx_bytes_sec),
    MIN(net_tx_bytes_sec), AVG(net_tx_bytes_sec), MAX(net_tx_bytes_sec)
FROM raw_samples
WHERE ts_millis <= ?
GROUP BY (ts_millis / 60000) * 60000
"""

_ROLLUP_15M_SQL = """
INSERT OR REPLACE INTO rollup_15m (
    bucket_start_millis, sample_count,
    cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max,
    mem_used_bytes_min, mem_used_bytes_avg, mem_used_bytes_max,
    gpu_util_pct_min, gpu_util_pct_avg, gpu_util_pct_max,
    npu_util_pct_min, npu_util_pct_avg, npu_util_pct_max,
    cpu_temp_c_min, cpu_temp_c_avg, cpu_temp_c_max,
    net_rx_bytes_sec_min, net_rx_bytes_sec_avg, net_rx_bytes_sec_max,
    net_tx_bytes_sec_min, net_tx_bytes_sec_avg, net_tx_bytes_sec_max
)
SELECT
    (bucket_start_millis / 900000) * 900000,
    SUM(sample_count),
    MIN(cpu_total_pct_min), AVG(cpu_total_pct_avg), MAX(cpu_total_pct_max),
    MIN(mem_used_bytes_min), AVG(mem_used_bytes_avg), MAX(mem_used_bytes_max),
    MIN(gpu_util_pct_min), AVG(gpu_util_pct_avg), MAX(gpu_util_pct_max),
    MIN(npu_util_pct_min), AVG(npu_util_pct_avg), MAX(npu_util_pct_max),
    MIN(cpu_temp_c_min), AVG(cpu_temp_c_avg), MAX(cpu_temp_c_max),
    MIN(net_rx_bytes_sec_min), AVG(net_rx_bytes_sec_avg), MAX(net_rx_bytes_sec_max),
    MIN(net_tx_bytes_sec_min), AVG(net_tx_bytes_sec_avg), MAX(net_tx_bytes_sec_max)
FROM rollup_1m
WHERE bucket_start_millis <= ?
GROUP BY (bucket_start_millis / 900000) * 900000
"""


def _to_epoch_ms(value) -> int:
    from datetime import datetime, timezone as _timezone

    if not isinstance(value, datetime):
        raise TypeError("expected datetime")
    if value.tzinfo is None:
        value = value.replace(tzinfo=_timezone.utc)
    return int(value.timestamp() * 1000)


def _from_epoch_ms(ms: int):
    from datetime import datetime, timezone as _timezone

    return datetime.fromtimestamp(ms / 1000.0, tz=_timezone.utc)


def _pressure_from(state: Optional[str], percent: Optional[float]) -> str:
    if state in _PRESSURE_TO_PCT:
        return state
    if percent is None:
        return "nominal"
    if percent < 45:
        return "nominal"
    if percent < 80:
        return "warning"
    return "critical"


def _thermal_columns(thermal: Optional[ThermalReading]) -> Tuple[Optional[float], Optional[float]]:
    if thermal is None:
        return None, None
    if "gpu" in thermal.sensor.lower():
        return None, thermal.celsius
    return thermal.celsius, None


def _availability_mask(snapshot: SystemSnapshot) -> int:
    mask = _MASK_CPU | _MASK_RAM | _MASK_NETWORK  # always present in SystemSnapshot
    if snapshot.gpu is not None:
        mask |= _MASK_GPU
    if snapshot.npu is not None:
        mask |= _MASK_NPU
    if snapshot.thermal is not None:
        mask |= _MASK_THERMALS
    if snapshot.brightness is not None:
        mask |= _MASK_BRIGHTNESS
    return mask


def _metric_value_from_columns(value_num, value_text) -> Optional[ModuleMetricValue]:
    """``value_num`` wins; a ``value_text`` of exactly "true"/"false" decodes
    as a bool (v2.sql stores booleans as text), anything else as text. Both
    NULL has no representable value — callers skip such rows."""
    if value_num is not None:
        return ModuleMetricValue.of_number(float(value_num))
    if value_text is None:
        return None
    if value_text == "true":
        return ModuleMetricValue.of_bool(True)
    if value_text == "false":
        return ModuleMetricValue.of_bool(False)
    return ModuleMetricValue.of_text(str(value_text))


def _snapshot_row(snapshot: SystemSnapshot) -> Tuple:
    cpu_temp, gpu_temp = _thermal_columns(snapshot.thermal)
    return (
        _to_epoch_ms(snapshot.timestamp),
        float(snapshot.cpu.usage_percent),
        None,  # cpu_user_pct — not modeled in v1 snapshots
        None,  # cpu_system_pct
        None,  # load_avg_1m
        int(snapshot.memory.total_bytes),
        int(snapshot.memory.used_bytes),
        None,  # mem_available_bytes — derivable, kept NULL per schema
        None,  # swap_used_bytes
        _PRESSURE_TO_PCT.get(snapshot.memory.pressure, 25.0),
        float(snapshot.gpu.usage_percent) if snapshot.gpu is not None else None,
        float(snapshot.npu.usage_percent) if snapshot.npu is not None else None,
        None,  # npu_power_mw
        cpu_temp,
        gpu_temp,
        snapshot.memory.pressure,  # thermal_state mirrors the enum (lossless)
        float(snapshot.brightness.level * 100) if snapshot.brightness is not None else None,
        float(snapshot.network.bytes_per_second_in),
        float(snapshot.network.bytes_per_second_out),
        _availability_mask(snapshot),
    )


@dataclass(frozen=True)
class HistoryPoint:
    timestamp_ms: int
    cpu_avg: float
    cpu_max: float
    memory_used_avg: int
    memory_total_bytes: int
    gpu_avg: Optional[float]
    thermal_avg: Optional[float]
    net_in_avg: float
    net_out_avg: float


@dataclass(frozen=True)
class StoreStats:
    raw_count: int
    rollup_1m_count: int
    rollup_15m_count: int
    database_path: str


@dataclass(frozen=True)
class ModuleSampleRow:
    """One ``module_samples`` row (v2.sql): a single metric of one module at
    one tick. Decoding collapses the schema's storage ambiguity: a stored
    ``value_text`` of exactly "true"/"false" reads back as a bool value —
    bool and text metrics share ``value_text`` per the v2.sql mapping.
    """

    module_id: str
    timestamp_ms: int
    key: str
    value: ModuleMetricValue


class MetricsStore:
    """Buffered, single-writer SQLite persistence for telemetry (ADR-0003).

    One instance owns one connection; treat it as the single writer (same
    actor-style discipline as the Swift store).
    """

    max_buffer = 600

    def __init__(self, database_path) -> None:
        path = Path(database_path)
        if path.parent and str(path.parent):
            path.parent.mkdir(parents=True, exist_ok=True)
        self.database_path = path
        self._snapshots: Deque[SystemSnapshot] = deque(maxlen=self.max_buffer)
        self._conn = sqlite3.connect(str(path), isolation_level=None, check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._conn.execute("PRAGMA auto_vacuum = INCREMENTAL")
        self._conn.execute("PRAGMA journal_mode = WAL")
        self._conn.execute("PRAGMA busy_timeout = 5000")
        self._conn.execute("PRAGMA synchronous = NORMAL")
        self._conn.executescript(SCHEMA_SQL)
        self._conn.execute(
            "INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) "
            "VALUES (1, 'v1-baseline', ?)",
            (int(time.time() * 1000),),
        )
        self._conn.executescript(SCHEMA_V2_SQL)
        self._conn.execute(
            "INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) "
            "VALUES (2, 'v2-workstation-modules', ?)",
            (int(time.time() * 1000),),
        )

    # -- lifecycle -----------------------------------------------------------

    @classmethod
    def default_database_path(cls) -> Path:
        state_home = os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state")
        return Path(state_home) / "argus" / "metrics.sqlite"

    def close(self) -> None:
        self._conn.close()

    def __enter__(self) -> "MetricsStore":
        return self

    def __exit__(self, exc_type, exc, traceback) -> None:
        self.close()

    # -- raw samples ----------------------------------------------------------

    def record(self, snapshot: SystemSnapshot) -> None:
        """Buffer one snapshot; the deque drops the oldest beyond ``max_buffer``."""
        self._snapshots.append(snapshot)

    @property
    def buffered_snapshot_count(self) -> int:
        return len(self._snapshots)

    def flush_snapshots(self) -> int:
        """Batch-insert buffered snapshots in one transaction; returns row count.

        On any error the transaction rolls back whole and the buffer is kept.
        """
        if not self._snapshots:
            return 0
        rows = [_snapshot_row(snapshot) for snapshot in self._snapshots]
        try:
            self._conn.execute("BEGIN IMMEDIATE")
            self._conn.executemany(_INSERT_RAW_SQL, rows)
            self._conn.execute("COMMIT")
        except BaseException:
            try:
                self._conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise
        self._snapshots.clear()
        return len(rows)

    # -- rollups & retention ---------------------------------------------------

    def run_rollups(self, now_ms: Optional[int] = None) -> None:
        now = int(now_ms) if now_ms is not None else int(time.time() * 1000)
        self._conn.execute(_ROLLUP_1M_SQL, (now,))
        self._conn.execute(_ROLLUP_15M_SQL, (now,))

    def prune(self, now_ms: Optional[int] = None) -> None:
        now = int(now_ms) if now_ms is not None else int(time.time() * 1000)
        try:
            self._conn.execute("BEGIN IMMEDIATE")
            self._conn.execute(
                "DELETE FROM raw_samples WHERE ts_millis < ?", (now - RAW_RETENTION_MS,)
            )
            self._conn.execute(
                "DELETE FROM rollup_1m WHERE bucket_start_millis < ?",
                (now - ROLLUP_RETENTION_MS,),
            )
            self._conn.execute(
                "DELETE FROM rollup_15m WHERE bucket_start_millis < ?",
                (now - ROLLUP_RETENTION_MS,),
            )
            self._conn.execute("COMMIT")
        except BaseException:
            try:
                self._conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise
        self._conn.execute("PRAGMA incremental_vacuum(64)")

    # -- queries -----------------------------------------------------------------

    def query_history(self, window: str, now_ms: Optional[int] = None) -> List[HistoryPoint]:
        """Chart points for `1h`/`24h`/`7d`/`30d` (rollups with raw fallback)."""
        if window not in WINDOW_MS:
            raise ValueError(f"unknown history window: {window!r}")
        now = int(now_ms) if now_ms is not None else int(time.time() * 1000)
        start = now - WINDOW_MS[window]

        if window == "1h":
            return self._raw_history(start, now)
        if window in ("24h", "7d"):
            points = self._rollup_history("rollup_1m", start, now)
            return points if points else self._raw_history(start, now)
        points_15m = self._rollup_history("rollup_15m", start, now)
        if points_15m:
            return points_15m
        points_1m = self._rollup_history("rollup_1m", start, now)
        return points_1m if points_1m else self._raw_history(start, now)

    def _raw_history(self, start_ms: int, end_ms: int) -> List[HistoryPoint]:
        rows = self._conn.execute(
            """
            SELECT ts_millis, cpu_total_pct, mem_used_bytes, mem_total_bytes,
                   gpu_util_pct, COALESCE(cpu_temp_c, gpu_temp_c),
                   net_rx_bytes_sec, net_tx_bytes_sec
            FROM raw_samples
            WHERE ts_millis >= ? AND ts_millis <= ?
            ORDER BY ts_millis ASC
            """,
            (start_ms, end_ms),
        ).fetchall()
        return [
            HistoryPoint(
                timestamp_ms=int(row[0]),
                cpu_avg=float(row[1] or 0.0),
                cpu_max=float(row[1] or 0.0),
                memory_used_avg=int(round(float(row[2] or 0.0))),
                memory_total_bytes=int(row[3] or 0),
                gpu_avg=None if row[4] is None else float(row[4]),
                thermal_avg=None if row[5] is None else float(row[5]),
                net_in_avg=float(row[6] or 0.0),
                net_out_avg=float(row[7] or 0.0),
            )
            for row in rows
        ]

    def _rollup_history(self, table: str, start_ms: int, end_ms: int) -> List[HistoryPoint]:
        memory_total = self._latest_memory_total_bytes()
        rows = self._conn.execute(
            f"""
            SELECT bucket_start_millis, cpu_total_pct_avg, cpu_total_pct_max,
                   mem_used_bytes_avg, gpu_util_pct_avg, cpu_temp_c_avg,
                   net_rx_bytes_sec_avg, net_tx_bytes_sec_avg
            FROM {table}
            WHERE bucket_start_millis >= ? AND bucket_start_millis <= ?
            ORDER BY bucket_start_millis ASC
            """,
            (start_ms, end_ms),
        ).fetchall()
        return [
            HistoryPoint(
                timestamp_ms=int(row[0]),
                cpu_avg=float(row[1] or 0.0),
                cpu_max=float(row[2] or 0.0),
                memory_used_avg=int(round(float(row[3] or 0.0))),
                memory_total_bytes=memory_total,
                gpu_avg=None if row[4] is None else float(row[4]),
                thermal_avg=None if row[5] is None else float(row[5]),
                net_in_avg=float(row[6] or 0.0),
                net_out_avg=float(row[7] or 0.0),
            )
            for row in rows
        ]

    def _latest_memory_total_bytes(self) -> int:
        row = self._conn.execute(
            "SELECT mem_total_bytes FROM raw_samples WHERE mem_total_bytes IS NOT NULL "
            "ORDER BY ts_millis DESC LIMIT 1"
        ).fetchone()
        return int(row[0]) if row else 0

    def query_raw_snapshots(self, since_ms: int, until_ms: int) -> List[SystemSnapshot]:
        rows = self._conn.execute(_RAW_SELECT_SQL, (int(since_ms), int(until_ms))).fetchall()
        return [self._snapshot_from_row(row) for row in rows]

    @staticmethod
    def _snapshot_from_row(row: sqlite3.Row) -> SystemSnapshot:
        cpu_temp = None if row[8] is None else float(row[8])
        gpu_temp = None if row[9] is None else float(row[9])
        if cpu_temp is not None:
            thermal: Optional[ThermalReading] = ThermalReading(sensor="CPU", celsius=cpu_temp)
        elif gpu_temp is not None:
            thermal = ThermalReading(sensor="GPU", celsius=gpu_temp)
        else:
            thermal = None
        brightness_pct = None if row[10] is None else float(row[10])
        return SystemSnapshot(
            timestamp=_from_epoch_ms(int(row[0])),
            cpu=CpuMetrics(usage_percent=float(row[1] or 0.0)),
            memory=MemoryMetrics(
                total_bytes=int(row[2] or 0),
                used_bytes=int(row[3] or 0),
                pressure=_pressure_from(row[5], None if row[4] is None else float(row[4])),
            ),
            network=NetworkThroughput(
                bytes_per_second_in=int(float(row[11] or 0.0)),
                bytes_per_second_out=int(float(row[12] or 0.0)),
            ),
            gpu=None if row[6] is None else GpuMetrics(usage_percent=float(row[6])),
            npu=None if row[7] is None else NpuMetrics(usage_percent=float(row[7])),
            thermal=thermal,
            brightness=(
                None if brightness_pct is None else DisplayBrightness(level=brightness_pct / 100)
            ),
        )

    # -- app_config -----------------------------------------------------------------

    def get_config(self, key: str) -> Optional[str]:
        row = self._conn.execute(
            'SELECT value FROM app_config WHERE "key" = ?', (key,)
        ).fetchone()
        return None if row is None else str(row[0])

    def set_config(self, key: str, value: str) -> None:
        self._conn.execute(
            'INSERT OR REPLACE INTO app_config ("key", value, updated_at_millis) '
            "VALUES (?, ?, ?)",
            (key, value, int(time.time() * 1000)),
        )

    # -- module samples & events (v2 — ADR-0007) ---------------------------------

    def record_module_snapshot(self, snapshot: ModuleSnapshot) -> None:
        """Insert one ``module_samples`` row per metric key in one transaction.

        ``number`` metrics land in ``value_num``; ``text`` and ``bool``
        ("true"/"false") land in ``value_text`` (v2.sql mapping). An empty
        metrics dict is a no-op.
        """
        ts_millis = _to_epoch_ms(snapshot.timestamp)
        rows = []
        for key in sorted(snapshot.metrics):
            value = snapshot.metrics[key]
            if value.kind == "number" and value.number is not None:
                rows.append((snapshot.module_id, ts_millis, key, float(value.number), None))
            elif value.kind == "bool" and value.boolean is not None:
                rows.append(
                    (snapshot.module_id, ts_millis, key, None, "true" if value.boolean else "false")
                )
            elif value.text is not None:
                rows.append((snapshot.module_id, ts_millis, key, None, str(value.text)))
        if not rows:
            return
        try:
            self._conn.execute("BEGIN IMMEDIATE")
            self._conn.executemany(
                "INSERT INTO module_samples (module, ts_millis, key, value_num, value_text) "
                "VALUES (?, ?, ?, ?, ?)",
                rows,
            )
            self._conn.execute("COMMIT")
        except BaseException:
            try:
                self._conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise

    def query_module_samples(
        self, module_id: str, since_ms: int, until_ms: int
    ) -> List[ModuleSampleRow]:
        """Reconstruct metric rows for one module over ``[since, until]``,
        ascending by time then key. Rows with both value columns NULL (never
        written by this store) are skipped defensively."""
        rows = self._conn.execute(
            "SELECT ts_millis, key, value_num, value_text FROM module_samples "
            "WHERE module = ? AND ts_millis >= ? AND ts_millis <= ? "
            "ORDER BY ts_millis ASC, key ASC",
            (str(module_id), int(since_ms), int(until_ms)),
        ).fetchall()
        samples = []
        for row in rows:
            value = _metric_value_from_columns(row[2], row[3])
            if value is None:
                continue
            samples.append(
                ModuleSampleRow(
                    module_id=str(module_id),
                    timestamp_ms=int(row[0]),
                    key=str(row[1]),
                    value=value,
                )
            )
        return samples

    def record_event(self, event: WorkstationEvent) -> None:
        """Insert one ``events`` row. The event's ``id`` is not persisted —
        the table has no UUID column (v2.sql); ``query_events`` re-derives
        identity from the rowid."""
        self._conn.execute(
            "INSERT INTO events (ts_millis, module, kind, text) VALUES (?, ?, ?, ?)",
            (_to_epoch_ms(event.timestamp), event.module_id, event.kind, event.text),
        )

    def query_events(self, limit: int = 50) -> List[WorkstationEvent]:
        """Latest events, newest first (ties: later insert first). Row
        identity is re-derived from the rowid as a stable UUID, so repeated
        queries return identical ids."""
        rows = self._conn.execute(
            "SELECT id, ts_millis, module, kind, text FROM events "
            "ORDER BY ts_millis DESC, id DESC LIMIT ?",
            (int(limit),),
        ).fetchall()
        return [
            WorkstationEvent(
                id=uuid.UUID(int=int(row[0])),
                timestamp=_from_epoch_ms(int(row[1])),
                module_id=str(row[2]),
                kind=str(row[3]),
                text=str(row[4]),
            )
            for row in rows
        ]

    # -- stats -------------------------------------------------------------------------

    def stats(self) -> StoreStats:
        return StoreStats(
            raw_count=self._table_count("raw_samples"),
            rollup_1m_count=self._table_count("rollup_1m"),
            rollup_15m_count=self._table_count("rollup_15m"),
            database_path=str(self.database_path),
        )

    def _table_count(self, table: str) -> int:
        return int(self._conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0])
