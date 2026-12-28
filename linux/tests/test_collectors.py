"""Collector tests against fixture /proc and /sys trees (run on any POSIX host)."""

import tempfile
import unittest
from pathlib import Path

from argus_linux.collectors import (
    CpuMemoryCollector,
    HardwareSensorCollector,
    NetworkCollector,
    collect_snapshot,
)
from argus_linux.models import MemoryMetrics


class FakeClock:
    def __init__(self, start: float = 1000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


def write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)


class CpuMemoryCollectorTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.proc = Path(self._tmp.name) / "proc"
        self.sys = Path(self._tmp.name) / "sys"

    def _write_stat(self, user: int, system: int, idle: int) -> None:
        write(
            self.proc / "stat",
            f"cpu  {user} 0 {system} {idle} 0 0 0 0 0 0\n"
            "cpu0 100 0 50 850 0 0 0 0 0 0\n",
        )

    def test_cpu_tick_delta(self) -> None:
        collector = CpuMemoryCollector(proc_root=self.proc, sys_root=self.sys)
        self._write_stat(user=1000, system=500, idle=8500)
        self.assertEqual(collector.cpu_ticks(), (1500, 10000))
        # First tick has no previous sample — 0% by definition.
        self.assertEqual(collector.cpu_usage_percent(), 0.0)

        self._write_stat(user=2000, system=1000, idle=9500)
        # busy 1500 -> 3000 (+1500), total 10000 -> 12500 (+2500) = 60%.
        self.assertAlmostEqual(collector.cpu_usage_percent(), 60.0)

    def test_cpu_unreadable_proc_reports_zero(self) -> None:
        collector = CpuMemoryCollector(proc_root=self.proc, sys_root=self.sys)
        self.assertEqual(collector.cpu_ticks(), None)
        self.assertEqual(collector.cpu_usage_percent(), 0.0)

    def test_meminfo_pressure_thresholds(self) -> None:
        collector = CpuMemoryCollector(proc_root=self.proc, sys_root=self.sys)

        def write_meminfo(available_kb: int) -> None:
            write(
                self.proc / "meminfo",
                "MemTotal:       16384000 kB\n"
                "MemFree:        4000000 kB\n"
                f"MemAvailable:   {available_kb} kB\n"
                "Buffers:          500000 kB\n"
                "Cached:          3600000 kB\n"
                "SwapTotal:      2000000 kB\n"
                "SwapFree:       2000000 kB\n",
            )

        write_meminfo(8192000)  # 50% available
        self.assertEqual(
            collector.read_memory(),
            MemoryMetrics(
                total_bytes=16384000 * 1024,
                used_bytes=(16384000 - 8192000) * 1024,
                pressure="nominal",
            ),
        )

        write_meminfo(2457600)  # 15% available
        self.assertEqual(collector.read_memory().pressure, "warning")

        write_meminfo(819200)  # 5% available
        self.assertEqual(collector.read_memory().pressure, "critical")

        self.assertEqual(collector.read_swap_used_bytes(), 0)

    def test_meminfo_unreadable_returns_none(self) -> None:
        collector = CpuMemoryCollector(proc_root=self.proc, sys_root=self.sys)
        self.assertIsNone(collector.read_memory())


class NetworkCollectorTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.proc = Path(self._tmp.name) / "proc"

    def _write_dev(self, eth_rx: int, eth_tx: int) -> None:
        write(
            self.proc / "net" / "dev",
            "Inter-|   Receive                                                |  Transmit\n"
            " face |bytes    packets errs drop fifo frame compressed multicast|bytes    "
            "packets errs drop fifo colls carrier compressed\n"
            "    lo: 9999999    123    0    0    0     0          0         0  9999999     "
            "98    0    0    0     0       0          0\n"
            f"  eth0: {eth_rx}    456    0    0    0     0          0         0  {eth_tx}     "
            "789    0    0    0     0       0          0\n"
            " wlan0: 500000     12     0    0    0     0          0         0  100000      "
            "9     0    0    0     0       0          0\n",
        )

    def test_net_delta_skips_loopback(self) -> None:
        clock = FakeClock()
        collector = NetworkCollector(proc_root=self.proc, clock=clock)

        self._write_dev(eth_rx=1_000_000, eth_tx=2_000_000)
        # wlan0 adds rx 500000 / tx 100000; lo must be ignored entirely.
        self.assertEqual(collector.interface_totals(), (1_500_000, 2_100_000))
        self.assertEqual(collector.throughput().bytes_per_second_in, 0)

        self._write_dev(eth_rx=2_000_000, eth_tx=2_200_000)
        clock.advance(2.0)
        # deltas: rx +1_000_000 (wlan0 unchanged, lo ignored), tx +100_000 over 2s.
        throughput = collector.throughput()
        self.assertEqual(throughput.bytes_per_second_in, 500_000)
        self.assertEqual(throughput.bytes_per_second_out, 100_000)

    def test_net_unreadable_proc_reports_zero(self) -> None:
        collector = NetworkCollector(proc_root=self.proc, clock=FakeClock())
        self.assertEqual(collector.interface_totals(), None)
        self.assertEqual(collector.throughput().bytes_per_second_in, 0)


class HardwareSensorCollectorTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.sys = Path(self._tmp.name) / "sys"

    def test_hwmon_prefers_package_label(self) -> None:
        base = self.sys / "class" / "hwmon"
        write(base / "hwmon0" / "temp1_input", "45000")
        write(base / "hwmon0" / "temp1_label", "Package id 0")
        write(base / "hwmon0" / "temp2_input", "44000")
        write(base / "hwmon0" / "temp2_label", "Core 0")

        thermal = HardwareSensorCollector(sys_root=self.sys).thermal()
        self.assertEqual(thermal.sensor, "Package id 0")
        self.assertEqual(thermal.celsius, 45.0)

    def test_hwmon_averages_and_filters_garbage(self) -> None:
        base = self.sys / "class" / "hwmon" / "hwmon0"
        write(base / "temp1_input", "150000")  # 150 °C — out of the 15..115 window
        write(base / "temp2_input", "5000")    # 5 °C  — out of the window
        write(base / "temp3_input", "40000")   # 40 °C
        write(base / "temp4_input", "50000")   # 50 °C

        thermal = HardwareSensorCollector(sys_root=self.sys).thermal()
        self.assertEqual(thermal.sensor, "average")
        self.assertEqual(thermal.celsius, 45.0)

    def test_backlight_brightness(self) -> None:
        base = self.sys / "class" / "backlight" / "acpi_video0"
        write(base / "brightness", "375")
        write(base / "max_brightness", "750")
        self.assertEqual(HardwareSensorCollector(sys_root=self.sys).brightness().level, 0.5)

    def test_gpu_busy_percent(self) -> None:
        drm = self.sys / "class" / "drm"
        write(drm / "card0" / "device" / "gpu_busy_percent", "42")
        write(drm / "card1" / "device" / "gpu_busy_percent", "N/A")  # skipped
        self.assertEqual(HardwareSensorCollector(sys_root=self.sys).gpu_busy_percent(), 42.0)

    def test_missing_sys_never_crashes(self) -> None:
        sensors = HardwareSensorCollector(sys_root=self.sys)
        self.assertIsNone(sensors.thermal())
        self.assertIsNone(sensors.brightness())
        self.assertIsNone(sensors.gpu_busy_percent())

        snapshot = collect_snapshot(
            CpuMemoryCollector(proc_root=Path(self._tmp.name) / "empty-proc", sys_root=self.sys),
            NetworkCollector(proc_root=Path(self._tmp.name) / "empty-proc"),
            sensors,
        )
        self.assertEqual(snapshot.cpu.usage_percent, 0.0)
        self.assertEqual(snapshot.memory.total_bytes, 0)
        self.assertIsNone(snapshot.gpu)
        self.assertIsNone(snapshot.thermal)
        self.assertIsNone(snapshot.brightness)


if __name__ == "__main__":
    unittest.main()
