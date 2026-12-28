"""Native Linux telemetry collectors — pure ``/proc`` and ``/sys`` parsers.

Every parser takes injectable ``proc_root``/``sys_root`` paths (ADR-0006) so
the whole module is unit-testable with fixture directories on any POSIX host,
including the macOS dev machine. Collectors never crash when a source file is
missing or unreadable — they report ``None``/defaults and the next tick tries
again (same contract as the Swift ``Collector`` protocol).
"""
from __future__ import annotations

import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

from argus_linux.models import (
    CpuMetrics,
    DisplayBrightness,
    GpuMetrics,
    MemoryMetrics,
    NetworkThroughput,
    SystemSnapshot,
    ThermalReading,
)

# Sane hwmon temperature window in °C (millidegree inputs outside this are
# treated as disconnected/garbage sensors, not real readings).
_MIN_TEMP_C = 15.0
_MAX_TEMP_C = 115.0

# Memory-pressure derivation from MemAvailable/MemTotal (documented rule —
# keep in sync with docs/specs once cross-platform pressure is unified).
_NOMINAL_AVAILABLE_RATIO = 0.25
_WARNING_AVAILABLE_RATIO = 0.10


def _read_text(path: Path) -> Optional[str]:
    try:
        return path.read_text()
    except OSError:
        return None


def _read_int(path: Path) -> Optional[int]:
    text = _read_text(path)
    if text is None:
        return None
    try:
        return int(text.strip())
    except ValueError:
        return None


class CpuMemoryCollector:
    """CPU utilization from ``/proc/stat`` tick deltas + RAM from ``/proc/meminfo``."""

    def __init__(
        self, proc_root: Path = Path("/proc"), sys_root: Path = Path("/sys")
    ) -> None:
        self.proc_root = Path(proc_root)
        self.sys_root = Path(sys_root)
        self._prev_ticks: Optional[Tuple[int, int]] = None  # (busy, total)

    def cpu_ticks(self) -> Optional[Tuple[int, int]]:
        """(busy, total) jiffies from the aggregate ``cpu`` line, or ``None``.

        busy = user+nice+system+irq+softirq+steal; total = busy+idle+iowait.
        """
        text = _read_text(self.proc_root / "stat")
        if text is None:
            return None
        for line in text.splitlines():
            parts = line.split()
            if not parts or parts[0] != "cpu":
                continue
            # Pad to 8 values for kernels that report fewer fields.
            values = [int(part) for part in parts[1:9] if part.lstrip("-").isdigit()]
            values += [0] * (8 - len(values))
            user, nice, system, idle, iowait, irq, softirq, steal = values[:8]
            busy = user + nice + system + irq + softirq + steal
            total = busy + idle + iowait
            return busy, total
        return None

    def cpu_usage_percent(self) -> float:
        """CPU % between consecutive calls (0.0 on the first tick / when unreadable)."""
        ticks = self.cpu_ticks()
        if ticks is None:
            self._prev_ticks = None
            return 0.0
        previous = self._prev_ticks
        self._prev_ticks = ticks
        if previous is None:
            return 0.0
        busy_delta = ticks[0] - previous[0]
        total_delta = ticks[1] - previous[1]
        if total_delta <= 0:
            return 0.0
        return max(0.0, min(100.0, 100.0 * busy_delta / total_delta))

    def read_meminfo(self) -> Dict[str, int]:
        """``/proc/meminfo`` as a {name: kB} dict (empty when unreadable)."""
        info: Dict[str, int] = {}
        text = _read_text(self.proc_root / "meminfo")
        if text is None:
            return info
        for line in text.splitlines():
            key, separator, rest = line.partition(":")
            if not separator:
                continue
            fields = rest.split()
            if not fields:
                continue
            try:
                info[key.strip()] = int(fields[0])
            except ValueError:
                continue
        return info

    def read_memory(self) -> Optional[MemoryMetrics]:
        info = self.read_meminfo()
        total_kb = info.get("MemTotal", 0)
        available_kb = info.get("MemAvailable", 0)
        if total_kb <= 0 or available_kb < 0:
            return None
        total_bytes = total_kb * 1024
        available_bytes = available_kb * 1024
        used_bytes = max(0, total_bytes - available_bytes)

        ratio = available_bytes / total_bytes
        if ratio >= _NOMINAL_AVAILABLE_RATIO:
            pressure = "nominal"
        elif ratio >= _WARNING_AVAILABLE_RATIO:
            pressure = "warning"
        else:
            pressure = "critical"
        return MemoryMetrics(
            total_bytes=total_bytes, used_bytes=used_bytes, pressure=pressure
        )

    def read_swap_used_bytes(self) -> Optional[int]:
        info = self.read_meminfo()
        total_kb = info.get("SwapTotal", 0)
        free_kb = info.get("SwapFree", 0)
        if total_kb <= 0:
            return 0
        return max(0, (total_kb - free_kb) * 1024)


class NetworkCollector:
    """Interface throughput from ``/proc/net/dev`` byte-counter deltas (skips ``lo``)."""

    def __init__(
        self, proc_root: Path = Path("/proc"), clock: Callable[[], float] = time.monotonic
    ) -> None:
        self.proc_root = Path(proc_root)
        self._clock = clock
        self._prev: Optional[Tuple[int, int, float]] = None  # (rx_sum, tx_sum, t)

    def interface_totals(self) -> Optional[Tuple[int, int]]:
        """(rx_bytes, tx_bytes) summed across non-loopback interfaces, or ``None``."""
        text = _read_text(self.proc_root / "net" / "dev")
        if text is None:
            return None
        rx_total = 0
        tx_total = 0
        for line in text.splitlines():
            name_part, separator, rest = line.partition(":")
            if not separator:
                continue  # headers + anything without a colon
            name = name_part.strip()
            if not name or name == "lo":
                continue
            fields = rest.split()
            if len(fields) < 9:
                continue
            try:
                rx_total += int(fields[0])   # rx bytes
                tx_total += int(fields[8])   # tx bytes
            except ValueError:
                continue
        return rx_total, tx_total

    def throughput(self) -> NetworkThroughput:
        totals = self.interface_totals()
        now = self._clock()
        if totals is None:
            self._prev = None
            return NetworkThroughput(0, 0)
        previous = self._prev
        self._prev = (totals[0], totals[1], now)
        if previous is None:
            return NetworkThroughput(0, 0)
        elapsed = now - previous[2]
        if elapsed <= 0:
            return NetworkThroughput(0, 0)
        rx_delta = max(0, totals[0] - previous[0])
        tx_delta = max(0, totals[1] - previous[1])
        return NetworkThroughput(
            bytes_per_second_in=int(rx_delta / elapsed),
            bytes_per_second_out=int(tx_delta / elapsed),
        )


class HardwareSensorCollector:
    """Thermals, backlight, and GPU busy % from ``/sys`` (missing hardware → ``None``)."""

    def __init__(self, sys_root: Path = Path("/sys")) -> None:
        self.sys_root = Path(sys_root)

    def thermal(self) -> Optional[ThermalReading]:
        """Prefer a ``Package``-labelled die temp; otherwise average the sane readings."""
        hwmon_root = self.sys_root / "class" / "hwmon"
        candidates: List[Tuple[str, float]] = []
        try:
            hwmon_dirs = sorted(hwmon_root.iterdir())
        except OSError:
            return None
        for hwmon_dir in hwmon_dirs:
            if not hwmon_dir.is_dir():
                continue
            try:
                inputs = sorted(
                    hwmon_dir.glob("temp*_input"),
                    key=lambda p: _temp_index(p.name),
                )
            except OSError:
                continue
            for input_path in inputs:
                millidegrees = _read_int(input_path)
                if millidegrees is None:
                    continue
                celsius = millidegrees / 1000.0
                if not _MIN_TEMP_C <= celsius <= _MAX_TEMP_C:
                    continue
                label_path = hwmon_dir / (input_path.name[: -len("_input")] + "_label")
                label_text = _read_text(label_path)
                label = label_text.strip() if label_text else input_path.stem
                candidates.append((label, celsius))

        if not candidates:
            return None
        for label, celsius in candidates:
            if "package" in label.lower():
                return ThermalReading(sensor=label, celsius=celsius)
        average = sum(celsius for _, celsius in candidates) / len(candidates)
        return ThermalReading(sensor="average", celsius=average)

    def brightness(self) -> Optional[DisplayBrightness]:
        backlight_root = self.sys_root / "class" / "backlight"
        try:
            backlight_dirs = sorted(backlight_root.iterdir())
        except OSError:
            return None
        for backlight_dir in backlight_dirs:
            if not backlight_dir.is_dir():
                continue
            brightness = _read_int(backlight_dir / "brightness")
            maximum = _read_int(backlight_dir / "max_brightness")
            if brightness is None or not maximum or maximum <= 0:
                continue
            return DisplayBrightness(level=min(1.0, max(0.0, brightness / maximum)))
        return None

    def gpu_busy_percent(self) -> Optional[float]:
        """AMD ``gpu_busy_percent`` from the first ``drm/cardN`` device (0–100)."""
        drm_root = self.sys_root / "class" / "drm"
        try:
            entries = sorted(drm_root.iterdir())
        except OSError:
            return None
        for entry in entries:
            if not entry.name.startswith("card") or not entry.name[4:].isdigit():
                continue  # skip card0-eDP-1 style connectors
            text = _read_text(entry / "device" / "gpu_busy_percent")
            if text is None:
                continue
            try:
                value = float(text.strip())
            except ValueError:
                continue
            return max(0.0, min(100.0, value))
        return None


def _temp_index(name: str) -> int:
    digits = "".join(char for char in name if char.isdigit())
    return int(digits) if digits else 0


def collect_snapshot(
    cpu_memory: Optional[CpuMemoryCollector] = None,
    network: Optional[NetworkCollector] = None,
    sensors: Optional[HardwareSensorCollector] = None,
    now: Optional[datetime] = None,
) -> SystemSnapshot:
    """One ``SystemSnapshot`` from the three collectors.

    The collector objects hold delta state, so callers polling repeatedly pass
    the same instances (the CLI and UI do exactly that). NPU is not exposed by
    mainline Linux in v1 — always ``None``.
    """
    cpu_memory = cpu_memory or CpuMemoryCollector()
    network = network or NetworkCollector()
    sensors = sensors or HardwareSensorCollector()

    cpu_percent = cpu_memory.cpu_usage_percent()
    memory = cpu_memory.read_memory() or MemoryMetrics(0, 0, "nominal")
    gpu_percent = sensors.gpu_busy_percent()

    return SystemSnapshot(
        timestamp=now or datetime.now(timezone.utc),
        cpu=CpuMetrics(usage_percent=cpu_percent),
        memory=memory,
        network=network.throughput(),
        gpu=GpuMetrics(usage_percent=gpu_percent) if gpu_percent is not None else None,
        npu=None,
        thermal=sensors.thermal(),
        brightness=sensors.brightness(),
    )
