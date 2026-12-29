"""SQLite store + export tests against the exact shared/schema/v1.sql contract."""

import json
import sqlite3
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

from argus_linux.export import (
    CSV_COLUMNS,
    export_csv,
    export_envelope_json,
    suggested_filename,
)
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
from argus_linux.storage import HistoryPoint, MetricsStore

NOW_EPOCH = 1_700_000_000  # 2023-11-14T22:13:20Z, whole seconds for exact round-trips


def utc_datetime(epoch_seconds: float) -> datetime:
    return datetime.fromtimestamp(epoch_seconds, tz=timezone.utc)


def make_snapshot(
    epoch_seconds: float,
    cpu: float,
    mem_total: int,
    mem_used: int,
    pressure: str = "nominal",
    gpu: float = None,
    thermal=None,
    net_in: int = 0,
    net_out: int = 0,
    brightness: float = None,
) -> SystemSnapshot:
    return SystemSnapshot(
        timestamp=utc_datetime(epoch_seconds),
        cpu=CpuMetrics(usage_percent=cpu),
        memory=MemoryMetrics(total_bytes=mem_total, used_bytes=mem_used, pressure=pressure),
        network=NetworkThroughput(
            bytes_per_second_in=net_in, bytes_per_second_out=net_out
        ),
        gpu=GpuMetrics(usage_percent=gpu) if gpu is not None else None,
        thermal=thermal,
        brightness=DisplayBrightness(level=brightness) if brightness is not None else None,
    )


class StoreFixture(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.path = Path(self._tmp.name) / "metrics.sqlite"
        self.store = MetricsStore(self.path)
        self.addCleanup(self.store.close)

    def probe(self) -> sqlite3.Connection:
        connection = sqlite3.connect(str(self.path))
        self.addCleanup(connection.close)
        return connection


class OpenAndSchemaTests(StoreFixture):
    def test_wal_pragmas_and_migration_seed(self) -> None:
        probe = self.probe()
        self.assertEqual(
            probe.execute("PRAGMA journal_mode").fetchone()[0], "wal"
        )
        self.assertEqual(
            probe.execute(
                "SELECT version, name FROM schema_migrations ORDER BY version"
            ).fetchall(),
            [(1, "v1-baseline"), (2, "v2-workstation-modules")],
        )
        # Reopening the same database must not duplicate migration rows.
        reopen = MetricsStore(self.path)
        try:
            self.assertEqual(
                probe.execute("SELECT COUNT(*) FROM schema_migrations").fetchone()[0], 2
            )
        finally:
            reopen.close()
        self.assertEqual(self.store.stats().database_path, str(self.path))

    def test_stats_starts_empty(self) -> None:
        stats = self.store.stats()
        self.assertEqual(
            (stats.raw_count, stats.rollup_1m_count, stats.rollup_15m_count), (0, 0, 0)
        )


class RecordFlushRoundTripTests(StoreFixture):
    def test_flush_persists_and_round_trips(self) -> None:
        full = SystemSnapshot(
            timestamp=utc_datetime(NOW_EPOCH),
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
        minimal = make_snapshot(
            NOW_EPOCH + 10, cpu=10, mem_total=8_000, mem_used=4_000, pressure="critical",
            net_in=500, net_out=50,
        )

        self.store.record(full)
        self.store.record(minimal)
        self.assertEqual(self.store.buffered_snapshot_count, 2)

        inserted = self.store.flush_snapshots()
        self.assertEqual(inserted, 2)
        self.assertEqual(self.store.buffered_snapshot_count, 0)

        probe = self.probe()
        full_ms = NOW_EPOCH * 1000
        minimal_ms = (NOW_EPOCH + 10) * 1000
        # availability_mask bits: cpu|ram|gpu|npu|thermals|brightness|network
        self.assertEqual(
            probe.execute(
                "SELECT availability_mask FROM raw_samples WHERE ts_millis = ?",
                (full_ms,),
            ).fetchone()[0],
            127,
        )
        self.assertEqual(
            probe.execute(
                "SELECT availability_mask FROM raw_samples WHERE ts_millis = ?",
                (minimal_ms,),
            ).fetchone()[0],
            67,
        )
        # Pressure mapping 25/65/95 and thermal_state mirroring the enum.
        self.assertEqual(
            probe.execute(
                "SELECT thermal_state, mem_pressure_pct FROM raw_samples WHERE ts_millis = ?",
                (full_ms,),
            ).fetchone(),
            ("warning", 65.0),
        )
        self.assertEqual(
            probe.execute(
                "SELECT thermal_state, mem_pressure_pct FROM raw_samples WHERE ts_millis = ?",
                (minimal_ms,),
            ).fetchone(),
            ("critical", 95.0),
        )
        # "GPU" thermal routes to gpu_temp_c; cpu_temp_c stays NULL; 0.75 → 75%.
        self.assertEqual(
            probe.execute(
                "SELECT gpu_temp_c, cpu_temp_c, brightness_pct FROM raw_samples "
                "WHERE ts_millis = ?",
                (full_ms,),
            ).fetchone(),
            (65.5, None, 75.0),
        )

        stats = self.store.stats()
        self.assertEqual(
            (stats.raw_count, stats.rollup_1m_count, stats.rollup_15m_count), (2, 0, 0)
        )

        reconstructed = self.store.query_raw_snapshots(
            (NOW_EPOCH - 1) * 1000, (NOW_EPOCH + 60) * 1000
        )
        self.assertEqual(reconstructed, [full, minimal])


class RollupTests(StoreFixture):
    def test_1m_and_15m_aggregates(self) -> None:
        # 2023-11-14T22:13:00Z — aligned to a 1-minute boundary.
        t0 = 1_699_999_980
        bucket_a = t0 * 1000
        bucket_b = bucket_a + 60_000
        snapshots = [
            make_snapshot(t0, cpu=10, mem_total=16_000, mem_used=100, gpu=5),
            make_snapshot(t0 + 10, cpu=20, mem_total=16_000, mem_used=200, gpu=15),
            make_snapshot(t0 + 20, cpu=30, mem_total=16_000, mem_used=300, gpu=25),
            make_snapshot(t0 + 60, cpu=40, mem_total=16_000, mem_used=400),
            make_snapshot(t0 + 70, cpu=60, mem_total=16_000, mem_used=600),
        ]
        for snapshot in snapshots:
            self.store.record(snapshot)
        self.assertEqual(self.store.flush_snapshots(), 5)
        self.store.run_rollups(now_ms=(t0 + 120) * 1000)

        probe = self.probe()
        self.assertEqual(
            probe.execute(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, "
                "cpu_total_pct_max, mem_used_bytes_min, mem_used_bytes_avg, "
                "mem_used_bytes_max FROM rollup_1m WHERE bucket_start_millis = ?",
                (bucket_a,),
            ).fetchone(),
            (3, 10.0, 20.0, 30.0, 100, 200, 300),
        )
        self.assertEqual(
            probe.execute(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, "
                "cpu_total_pct_max FROM rollup_1m WHERE bucket_start_millis = ?",
                (bucket_b,),
            ).fetchone(),
            (2, 40.0, 50.0, 60.0),
        )
        # GPU averaged only over the three bucket-A rows that sampled it.
        self.assertEqual(
            probe.execute(
                "SELECT gpu_util_pct_avg FROM rollup_1m WHERE bucket_start_millis = ?",
                (bucket_a,),
            ).fetchone()[0],
            15.0,
        )
        self.assertEqual(
            probe.execute(
                "SELECT COUNT(*) FROM rollup_1m WHERE gpu_util_pct_avg IS NULL"
            ).fetchone()[0],
            1,
        )

        bucket_15 = (bucket_a // 900_000) * 900_000
        self.assertEqual(
            probe.execute(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, "
                "cpu_total_pct_max FROM rollup_15m WHERE bucket_start_millis = ?",
                (bucket_15,),
            ).fetchone(),
            (5, 10.0, 35.0, 60.0),
        )

        stats = self.store.stats()
        self.assertEqual(
            (stats.raw_count, stats.rollup_1m_count, stats.rollup_15m_count), (5, 2, 1)
        )


class PruneTests(StoreFixture):
    def test_raw_24h_and_rollup_30d_windows(self) -> None:
        now = NOW_EPOCH
        day = 86_400
        for offset, cpu in ((-31 * day, 11.0), (-2 * day, 22.0), (-3_600, 33.0)):
            self.store.record(
                make_snapshot(now + offset, cpu=cpu, mem_total=16_000, mem_used=1_000)
            )
        self.assertEqual(self.store.flush_snapshots(), 3)
        self.store.run_rollups(now_ms=now * 1000)
        self.store.prune(now_ms=now * 1000)

        # Raw keeps only the last hour; rollups keep everything inside 30d.
        stats = self.store.stats()
        self.assertEqual(
            (stats.raw_count, stats.rollup_1m_count, stats.rollup_15m_count), (1, 2, 2)
        )

        remaining = self.store.query_raw_snapshots((now - 3 * day) * 1000, now * 1000)
        self.assertEqual(len(remaining), 1)
        self.assertEqual(remaining[0].cpu.usage_percent, 33.0)

        # The 7d history still resolves from the surviving rollups.
        history = self.store.query_history("7d", now_ms=now * 1000)
        self.assertEqual(len(history), 2)


class HistoryTests(StoreFixture):
    def _seed_one_minute_bucket(self) -> None:
        snapshots = [
            make_snapshot(
                NOW_EPOCH - 59, cpu=10, mem_total=16_000, mem_used=100, gpu=80,
                thermal=ThermalReading(sensor="CPU", celsius=70), net_in=1_000, net_out=200,
            ),
            make_snapshot(
                NOW_EPOCH - 58, cpu=50, mem_total=16_000, mem_used=500, gpu=90,
                thermal=ThermalReading(sensor="CPU", celsius=72), net_in=2_000, net_out=400,
            ),
            make_snapshot(
                NOW_EPOCH - 57, cpu=90, mem_total=16_000, mem_used=900, gpu=100,
                thermal=ThermalReading(sensor="CPU", celsius=74), net_in=3_000, net_out=600,
            ),
        ]
        for snapshot in snapshots:
            self.store.record(snapshot)
        self.store.flush_snapshots()
        self.store.run_rollups(now_ms=NOW_EPOCH * 1000)

    def test_one_hour_reads_raw_ascending(self) -> None:
        self._seed_one_minute_bucket()
        points = self.store.query_history("1h", now_ms=NOW_EPOCH * 1000)
        self.assertEqual(len(points), 3)
        self.assertEqual([point.cpu_avg for point in points], [10.0, 50.0, 90.0])
        self.assertEqual([point.cpu_max for point in points], [10.0, 50.0, 90.0])
        self.assertEqual([point.memory_used_avg for point in points], [100, 500, 900])
        self.assertEqual(
            [point.memory_total_bytes for point in points], [16_000, 16_000, 16_000]
        )
        self.assertEqual([point.gpu_avg for point in points], [80.0, 90.0, 100.0])
        self.assertEqual([point.thermal_avg for point in points], [70.0, 72.0, 74.0])
        self.assertEqual([point.net_in_avg for point in points], [1_000.0, 2_000.0, 3_000.0])
        self.assertEqual([point.net_out_avg for point in points], [200.0, 400.0, 600.0])
        self.assertEqual(
            [point.timestamp_ms for point in points],
            sorted(point.timestamp_ms for point in points),
        )

    def test_24h_and_7d_read_rollup_1m(self) -> None:
        self._seed_one_minute_bucket()
        expected = HistoryPoint(
            timestamp_ms=1_699_999_920_000,
            cpu_avg=50.0,
            cpu_max=90.0,
            memory_used_avg=500,
            memory_total_bytes=16_000,
            gpu_avg=90.0,
            thermal_avg=72.0,
            net_in_avg=2_000.0,
            net_out_avg=400.0,
        )
        for window in ("24h", "7d"):
            self.assertEqual(
                self.store.query_history(window, now_ms=NOW_EPOCH * 1000), [expected]
            )

    def test_30d_reads_rollup_15m(self) -> None:
        self._seed_one_minute_bucket()
        points = self.store.query_history("30d", now_ms=NOW_EPOCH * 1000)
        self.assertEqual(len(points), 1)
        self.assertEqual(points[0].cpu_avg, 50.0)
        self.assertEqual(points[0].cpu_max, 90.0)
        self.assertEqual(points[0].memory_total_bytes, 16_000)

    def test_falls_back_to_raw_without_rollups(self) -> None:
        self.store.record(
            make_snapshot(NOW_EPOCH - 100, cpu=100, mem_total=4_000, mem_used=1_000)
        )
        self.store.record(
            make_snapshot(NOW_EPOCH - 50, cpu=50, mem_total=4_000, mem_used=1_000)
        )
        self.store.flush_snapshots()
        # NOTE: no run_rollups — rollup tables stay empty.
        for window in ("1h", "24h", "7d", "30d"):
            points = self.store.query_history(window, now_ms=NOW_EPOCH * 1000)
            self.assertEqual(len(points), 2, window)
            self.assertEqual([point.cpu_avg for point in points], [100.0, 50.0])
            self.assertEqual([point.gpu_avg for point in points], [None, None])
            self.assertEqual([point.thermal_avg for point in points], [None, None])

    def test_unknown_window_rejected(self) -> None:
        with self.assertRaises(ValueError):
            self.store.query_history("90d")


class ConfigTests(StoreFixture):
    def test_round_trip_and_overwrite(self) -> None:
        self.assertIsNone(self.store.get_config("missing"))
        self.store.set_config("install_label", "first")
        self.assertEqual(self.store.get_config("install_label"), "first")
        self.store.set_config("install_label", "second")
        self.assertEqual(self.store.get_config("install_label"), "second")
        self.store.set_config("analytics_opt_out", "true")
        self.assertEqual(self.store.get_config("analytics_opt_out"), "true")
        self.assertEqual(self.store.get_config("install_label"), "second")


class ExportTests(unittest.TestCase):
    def setUp(self) -> None:
        self.full = SystemSnapshot(
            timestamp=utc_datetime(0),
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
        self.minimal = make_snapshot(
            10, cpu=10, mem_total=8_000, mem_used=4_000, pressure="critical",
            net_in=500, net_out=50,
        )

    def test_csv_matches_export_v1_columns_and_cells(self) -> None:
        csv = export_csv([self.full, self.minimal])
        header = ",".join(CSV_COLUMNS)
        self.assertEqual(
            csv,
            header + "\n"
            "1970-01-01T00:00:00Z,42.5,17179869184,34359738368,warning,"
            "88.8,12.3,65.5,1048576,131072,0.75\n"
            "1970-01-01T00:00:10Z,10.0,4000,8000,critical,,,,500,50,\n",
        )

    def test_csv_empty_is_just_the_header(self) -> None:
        self.assertEqual(export_csv([]), ",".join(CSV_COLUMNS) + "\n")

    def test_envelope_json_matches_export_v1_section_5(self) -> None:
        payload = json.loads(
            export_envelope_json(
                [self.full, self.minimal],
                tier="1m",
                window_start=utc_datetime(NOW_EPOCH),
                window_end=utc_datetime(NOW_EPOCH + 3_600),
            )
        )
        self.assertEqual(payload["spec"], "argus-export")
        self.assertEqual(payload["version"], 1)
        self.assertEqual(payload["tier"], "1m")
        self.assertTrue(payload["generated_at"].endswith("Z"))
        self.assertEqual(
            payload["window"],
            {"start": "2023-11-14T22:13:20Z", "end": "2023-11-14T23:13:20Z"},
        )
        self.assertEqual(
            payload["host"], {"platform": "linux", "argus_version": "0.1.0"}
        )
        self.assertEqual(payload["samples"], [
            self.full.to_json_dict(), self.minimal.to_json_dict()
        ])

    def test_envelope_json_custom_host_fields(self) -> None:
        payload = json.loads(
            export_envelope_json(
                [],
                tier="15m",
                window_start=utc_datetime(NOW_EPOCH),
                window_end=utc_datetime(NOW_EPOCH + 3_600),
                platform="windows",
                argus_version="9.9.9",
            )
        )
        self.assertEqual(payload["tier"], "15m")
        self.assertEqual(payload["samples"], [])
        self.assertEqual(
            payload["host"], {"platform": "windows", "argus_version": "9.9.9"}
        )

    def test_suggested_filename_is_utc_and_colon_free(self) -> None:
        start = utc_datetime(NOW_EPOCH)
        end = utc_datetime(NOW_EPOCH + 3_600)
        self.assertEqual(
            suggested_filename("raw", ".csv", start, end),
            "argus_raw_20231114T221320Z_20231114T231320Z.csv",
        )
        self.assertEqual(
            suggested_filename("15m", "json", start, end),
            "argus_15m_20231114T221320Z_20231114T231320Z.json",
        )
        for name in (
            suggested_filename("raw", ".csv", start, end),
            suggested_filename("15m", "json", start, end),
        ):
            self.assertNotIn(":", name)


if __name__ == "__main__":
    unittest.main()
