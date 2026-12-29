"""Cross-platform export-v1 golden fixture parity (shared/specs/export-v1.md §1).

The fixtures under shared/specs/fixtures/ are the byte-level contract defined
by the Swift (ArgusCore) exporter. Python must match the CSV byte-for-byte,
and match the JSON envelope's structure, keys, and sample values after
normalizing the allowed-varying fields: ``generated_at`` (pinned in the
fixture), ``host.platform`` (``"linux"`` vs ``"macos"``), and — as a known
deviation of the frozen ``argus_linux`` models — explicit JSON ``null`` for
unsampled optional metrics where the locked contract (and Swift) omit the key.
Both encodings decode identically; see the fixture-omission assertions below.
"""

import json
import unittest
from datetime import datetime, timezone
from pathlib import Path

from argus_linux.export import CSV_COLUMNS, export_csv, export_envelope_json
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

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURES = REPO_ROOT / "shared" / "specs" / "fixtures"

T0 = datetime(2026, 12, 15, 12, 0, 0, tzinfo=timezone.utc)
T1 = datetime(2026, 12, 15, 12, 0, 1, tzinfo=timezone.utc)
PINNED_GENERATED_AT = "2026-12-15T12:05:00Z"


def golden_snapshots():
    full = SystemSnapshot(
        timestamp=T0,
        cpu=CpuMetrics(usage_percent=42.5),
        memory=MemoryMetrics(total_bytes=17179869184, used_bytes=8589934592, pressure="nominal"),
        network=NetworkThroughput(bytes_per_second_in=102400, bytes_per_second_out=20480),
        gpu=GpuMetrics(usage_percent=18.25),
        npu=NpuMetrics(usage_percent=5.5),
        thermal=ThermalReading(sensor="CPU", celsius=51.25),
        brightness=DisplayBrightness(level=0.75),
    )
    minimal = SystemSnapshot(
        timestamp=T1,
        cpu=CpuMetrics(usage_percent=12.5),
        memory=MemoryMetrics(total_bytes=17179869184, used_bytes=8589934592, pressure="nominal"),
        network=NetworkThroughput(bytes_per_second_in=0, bytes_per_second_out=0),
    )
    return [full, minimal]


def _strip_nulls(value):
    """Recursively drop keys mapped to JSON null (normalizes the known
    Python-models deviation: nulls where the locked contract omits the key)."""
    if isinstance(value, dict):
        return {key: _strip_nulls(item) for key, item in value.items() if item is not None}
    if isinstance(value, list):
        return [_strip_nulls(item) for item in value]
    return value


def _canonical(envelope):
    """Neutralize the allowed-varying fields, then re-dump with the shared
    compact+sorted encoding so equality is byte-precise over the rest."""
    normalized = _strip_nulls(envelope)
    normalized["host"]["platform"] = "macos"
    normalized["generated_at"] = "<generated-at>"
    return json.dumps(normalized, sort_keys=True, separators=(",", ":"))


class ExportGoldenFixtureTests(unittest.TestCase):

    def test_csv_matches_golden_fixture_byte_for_byte(self):
        fixture = (FIXTURES / "export-v1-raw.csv").read_bytes()
        produced = export_csv(golden_snapshots()).encode("utf-8")
        self.assertEqual(produced, fixture)
        self.assertEqual(len(CSV_COLUMNS), 11)

    def test_envelope_matches_golden_structure_and_values(self):
        produced = json.loads(
            export_envelope_json(
                golden_snapshots(),
                tier="raw",
                window_start=T0,
                window_end=T1,
                platform="linux",
                argus_version="0.1.0",
            )
        )
        fixture = json.loads((FIXTURES / "export-v1-raw.json").read_text())

        self.assertEqual(produced["spec"], fixture["spec"])
        self.assertEqual(produced["version"], fixture["version"])
        self.assertEqual(produced["tier"], fixture["tier"])
        self.assertEqual(produced["window"], fixture["window"])
        # Sample objects are value-identical to the Swift output once the
        # known null-vs-omitted deviation is normalized.
        self.assertEqual(_strip_nulls(produced["samples"]), fixture["samples"])
        self.assertEqual(produced["host"]["argus_version"], fixture["host"]["argus_version"])
        # The only two envelope fields allowed to differ between platforms.
        self.assertEqual(fixture["host"]["platform"], "macos")
        self.assertEqual(produced["host"]["platform"], "linux")
        self.assertEqual(fixture["generated_at"], PINNED_GENERATED_AT)
        self.assertRegex(produced["generated_at"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

    def test_envelope_matches_golden_after_canonicalization(self):
        produced_text = export_envelope_json(
            golden_snapshots(),
            tier="raw",
            window_start=T0,
            window_end=T1,
            platform="linux",
            argus_version="0.1.0",
        )
        fixture_text = (FIXTURES / "export-v1-raw.json").read_text()
        self.assertEqual(
            _canonical(json.loads(produced_text)),
            _canonical(json.loads(fixture_text)),
        )

    def test_fixture_locks_omitted_key_null_semantics(self):
        fixture = json.loads((FIXTURES / "export-v1-raw.json").read_text())
        full, minimal = fixture["samples"]

        # Populated row carries every metric with the exact golden values.
        self.assertEqual(full["cpu"], {"usagePercent": 42.5})
        self.assertEqual(full["memory"], {
            "pressure": "nominal", "totalBytes": 17179869184, "usedBytes": 8589934592,
        })
        self.assertEqual(full["gpu"], {"usagePercent": 18.25})
        self.assertEqual(full["npu"], {"usagePercent": 5.5})
        self.assertEqual(full["thermal"], {"celsius": 51.25, "sensor": "CPU"})
        self.assertEqual(full["brightness"], {"level": 0.75})
        self.assertEqual(full["timestamp"], "2026-12-15T12:00:00Z")

        # Minimal row: unsampled optionals are OMITTED keys (export-v1 §3),
        # never explicit nulls, never 0.
        for key in ("gpu", "npu", "thermal", "brightness"):
            self.assertNotIn(key, minimal)
        self.assertEqual(minimal["cpu"], {"usagePercent": 12.5})
        # Genuinely-zero network is a real 0, distinct from "sensor missing".
        self.assertEqual(minimal["network"], {
            "bytesPerSecondIn": 0, "bytesPerSecondOut": 0,
        })

    def test_fixture_minimal_row_uses_empty_cells_not_zeros(self):
        lines = (FIXTURES / "export-v1-raw.csv").read_text().splitlines()
        self.assertEqual(len(lines), 3)
        minimal = lines[2].split(",")

        # Missing sensors are empty cells (export-v1 §3) — never "0".
        self.assertEqual(minimal[5], "")   # gpu_usage_percent
        self.assertEqual(minimal[6], "")   # npu_usage_percent
        self.assertEqual(minimal[7], "")   # thermal_celsius
        self.assertEqual(minimal[10], "")  # display_brightness

        # Present values round-trip exactly.
        self.assertEqual(minimal[0], "2026-12-15T12:00:01Z")
        self.assertEqual(minimal[1], "12.5")
        self.assertEqual(minimal[2], "8589934592")
        self.assertEqual(minimal[4], "nominal")
        self.assertEqual(minimal[8], "0")
        self.assertEqual(minimal[9], "0")


if __name__ == "__main__":
    unittest.main()
