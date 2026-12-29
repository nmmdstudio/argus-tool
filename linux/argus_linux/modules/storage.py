"""Storage module — volume stats, SMART parsing, cache sizing, XDG Trash
(Milestone 11, ADR-0007).

Pure stdlib, offline. Mirrors the Swift ``StorageModule``
(``macos/Packages/ArgusCore/Sources/ArgusCore/Modules/StorageModule.swift``)
and its models (``ArgusShared/Models/StorageModels.swift``).

The only mutation is :func:`move_to_xdg_trash`, which moves items into the
freedesktop.org Trash — it never calls ``shutil.rmtree`` or ``os.unlink`` on
the target.
"""
from __future__ import annotations

import json
import os
import shutil
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any, List, Optional, Sequence, Tuple
from urllib.parse import quote

# ReclaimableCacheItem.kind wire values (mirror of the Swift ``Kind`` enum).
KIND_DERIVED_DATA = "derivedData"
KIND_XCODE_SIMULATORS = "xcodeSimulators"
KIND_HOMEBREW = "homebrew"
KIND_GRADLE = "gradle"
KIND_NODE_MODULES = "nodeModules"
KIND_DOCKER = "docker"
KIND_OTHER = "other"


# MARK: - Models


@dataclass(frozen=True)
class VolumeStatus:
    """One mounted volume's capacity reading (mirrors Swift ``VolumeStatus``).

    ``id`` defaults to ``mount_path``. ``name`` falls back to the mount path:
    ``statvfs`` has no localized volume name.
    """

    name: str
    mount_path: str
    total_bytes: int
    available_bytes: int
    used_bytes: int
    free_days_forecast: Optional[float] = None
    id: Optional[str] = None

    def __post_init__(self) -> None:
        if self.id is None:
            object.__setattr__(self, "id", self.mount_path)


@dataclass(frozen=True)
class SmartHealthSummary:
    """One disk's SMART / NVMe health reading (mirrors Swift
    ``SmartHealthSummary``). ``id`` defaults to ``device_name``; ``status``
    is "ok" / "fail" / "unknown" — text first, never colour-only."""

    device_name: str
    status: str
    wear_percent: Optional[float] = None
    temperature_c: Optional[float] = None
    power_on_hours: Optional[int] = None
    id: Optional[str] = None

    def __post_init__(self) -> None:
        if self.id is None:
            object.__setattr__(self, "id", self.device_name)


@dataclass(frozen=True)
class ReclaimableCacheItem:
    """One reclaimable developer cache (mirrors Swift
    ``ReclaimableCacheItem``). ``id`` defaults to ``path``; ``kind`` is one of
    the ``KIND_*`` wire values above."""

    name: str
    path: str
    kind: str
    size_bytes: int
    id: Optional[str] = None

    def __post_init__(self) -> None:
        if self.id is None:
            object.__setattr__(self, "id", self.path)


@dataclass(frozen=True)
class StorageSnapshot:
    """A point-in-time rollup of everything the storage module knows
    (mirrors Swift ``StorageSnapshot``)."""

    timestamp: datetime
    volumes: List[VolumeStatus]
    smart: List[SmartHealthSummary]
    caches: List[ReclaimableCacheItem]
    total_reclaimable_bytes: int
    status: str
    summary: str


# MARK: - Errors


class StorageError(Exception):
    """Base class for storage-module errors (mirrors Swift ``StorageError``)."""


class TargetMissingError(StorageError):
    """The canonicalized target does not exist on disk."""


class TargetIsAllowedRootError(StorageError):
    """The target is one of the allowed roots itself — roots are containers,
    never cleanable items."""


class OutsideAllowedRootsError(StorageError):
    """The target is not strictly inside any allowed root (traversal or
    symlink escape included)."""


# MARK: - Volume stats


def _to_days(value: Any) -> float:
    """A timestamp (``datetime`` or raw seconds) expressed in days."""
    if hasattr(value, "timestamp"):
        return value.timestamp() / 86_400.0
    return float(value) / 86_400.0


def days_until_full(free_bytes_history: Sequence[Tuple[Any, int]]) -> Optional[float]:
    """Days until the volume is full — same semantics as Swift
    ``StorageModule.daysUntilFull``: a least-squares linear regression over
    (time in days, free bytes), answered as ``latestFree / declineRate``.

    Returns ``None`` when there are fewer than 2 samples, the time span is
    zero, or the slope is >= 0 (not declining). Returns 0.0 when the latest
    reading is already 0 bytes free; the result is clamped non-negative.
    History is ordered oldest to newest.
    """
    if len(free_bytes_history) < 2:
        return None
    start = _to_days(free_bytes_history[0][0])
    points = [(_to_days(when) - start, float(free)) for when, free in free_bytes_history]
    span = points[-1][0] - points[0][0]
    if span <= 0:
        return None
    count = float(len(points))
    mean_x = sum(point[0] for point in points) / count
    mean_y = sum(point[1] for point in points) / count
    numerator = sum((point[0] - mean_x) * (point[1] - mean_y) for point in points)
    denominator = sum((point[0] - mean_x) ** 2 for point in points)
    if denominator <= 0:
        return None
    slope = numerator / denominator  # free bytes per day
    if slope >= 0:
        return None  # not declining
    latest_free = points[-1][1]
    if latest_free <= 0:
        return 0.0  # already full
    return max(0.0, latest_free / -slope)


def get_volume_status(
    mount_path: str,
    free_bytes_history: Optional[Sequence[Tuple[Any, int]]] = None,
) -> VolumeStatus:
    """One volume's capacity via ``os.statvfs`` (the Linux mirror of the
    Swift provider's per-volume ``URL.resourceValues`` reading)."""
    stats = os.statvfs(mount_path)
    fragment = stats.f_frsize
    total = stats.f_blocks * fragment
    available = stats.f_bavail * fragment
    used = (stats.f_blocks - stats.f_bfree) * fragment
    forecast = days_until_full(free_bytes_history) if free_bytes_history else None
    return VolumeStatus(
        name=mount_path,
        mount_path=mount_path,
        total_bytes=total,
        available_bytes=available,
        used_bytes=used,
        free_days_forecast=forecast,
    )


# MARK: - SMART parsing


def _is_number(value: Any) -> bool:
    """True for JSON numbers — bools are excluded (Python ``bool`` subclasses
    ``int``)."""
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def parse_smartctl_json(payload: str | bytes) -> List[SmartHealthSummary]:
    """Read-only parser for ``smartctl --json`` output — mirrors Swift
    ``StorageModule.parseSmartctlJSON``. Understands the NVMe shape
    (``nvme_smart_health_information_log.percentage_used`` / ``temperature``
    in Kelvin / ``power_on_hours``) and the SATA shape
    (``smart_status.passed`` / ``temperature.current`` in Celsius /
    ``power_on_time.hours``), plus top-level arrays and ``{"devices": [...]}``
    scan forms. Malformed input yields an empty list — never a raise.
    """
    try:
        if isinstance(payload, bytes):
            payload = payload.decode("utf-8", errors="replace")
        data = json.loads(payload)
    except ValueError:
        return []

    devices: List[dict] = []
    if isinstance(data, list):
        devices = [item for item in data if isinstance(item, dict)]
    elif isinstance(data, dict):
        nested = data.get("devices")
        if isinstance(nested, list):
            devices = [item for item in nested if isinstance(item, dict)]
        else:
            devices = [data]
    else:
        return []

    summaries: List[SmartHealthSummary] = []
    for device in devices:
        summary = _parse_smartctl_device(device)
        if summary is not None:
            summaries.append(summary)
    return summaries


def _parse_smartctl_device(device: dict) -> Optional[SmartHealthSummary]:
    info = device.get("device")
    device_name = "unknown"
    if isinstance(info, dict) and isinstance(info.get("name"), str):
        device_name = info["name"]
    elif isinstance(device.get("model_name"), str):
        device_name = device["model_name"]

    passed: Optional[bool] = None
    smart_status = device.get("smart_status")
    if isinstance(smart_status, dict) and isinstance(smart_status.get("passed"), bool):
        passed = smart_status["passed"]
    status = "unknown" if passed is None else ("ok" if passed else "fail")

    # NVMe: wear, temperature (Kelvin) and power-on hours in one log page.
    nvme = device.get("nvme_smart_health_information_log")
    if isinstance(nvme, dict):
        wear = nvme.get("percentage_used")
        temperature_k = nvme.get("temperature")
        hours = nvme.get("power_on_hours")
        return SmartHealthSummary(
            device_name=device_name,
            status=status,
            wear_percent=float(wear) if _is_number(wear) else None,
            temperature_c=(float(temperature_k) - 273.15) if _is_number(temperature_k) else None,
            power_on_hours=int(hours) if _is_number(hours) else None,
        )

    # SATA / ATA: passed status, temperature in Celsius, power-on hours.
    temperature = device.get("temperature")
    current = temperature.get("current") if isinstance(temperature, dict) else None
    power_on_time = device.get("power_on_time")
    hours = power_on_time.get("hours") if isinstance(power_on_time, dict) else None
    if passed is None and not _is_number(current) and not _is_number(hours):
        return None
    return SmartHealthSummary(
        device_name=device_name,
        status=status,
        wear_percent=None,
        temperature_c=float(current) if _is_number(current) else None,
        power_on_hours=int(hours) if _is_number(hours) else None,
    )


# MARK: - Cache sizing


def directory_size_bytes(path: str | Path, max_entries: int = 50_000) -> int:
    """Bounded recursive size of a directory: sums regular files only, skips
    symlinks (never followed, never double-counted), and stops after
    ``max_entries`` filesystem entries. Mirrors Swift
    ``StorageModule.directorySizeBytes``."""
    root = Path(path)
    if not root.is_dir():
        return 0
    total = 0
    visited = 0
    for directory, dirnames, filenames in os.walk(root, followlinks=False):
        kept: List[str] = []
        for name in dirnames:
            if visited >= max_entries:
                return total
            visited += 1
            full = os.path.join(directory, name)
            if os.path.islink(full):
                continue
            kept.append(name)
        dirnames[:] = kept
        for name in filenames:
            if visited >= max_entries:
                return total
            visited += 1
            full = os.path.join(directory, name)
            if os.path.islink(full):
                continue
            try:
                total += os.lstat(full).st_size
            except OSError:
                continue
    return total


def scan_reclaimable_caches(
    candidates: Sequence[Tuple[str, str, str | Path]],
) -> List[ReclaimableCacheItem]:
    """Sizes each ``(name, kind, path)`` candidate: existing non-empty
    directories become items, everything else is skipped. Mirrors Swift
    ``SystemStorageProvider.scanCaches``."""
    items: List[ReclaimableCacheItem] = []
    for name, kind, candidate_path in candidates:
        path = Path(candidate_path)
        if not path.is_dir():
            continue
        size = directory_size_bytes(path)
        if size <= 0:
            continue
        items.append(
            ReclaimableCacheItem(name=name, path=str(path), kind=kind, size_bytes=size)
        )
    return items


# MARK: - Safe clean-to-Trash (freedesktop.org XDG Trash spec)


def _is_strictly_inside(child: Path, root: Path) -> bool:
    """Path-component-aware strict containment (a bare string prefix would
    match siblings like ``/root-other`` against ``/root``)."""
    if child == root:
        return False
    root_str = str(root)
    if root_str == os.sep:
        return True
    return str(child).startswith(root_str + os.sep)


def move_to_xdg_trash(
    target: str | Path,
    allowed_roots: Sequence[str | Path],
    trash_dir: Optional[str | Path] = None,
    now: Optional[datetime] = None,
) -> Path:
    """Move ``target`` into the freedesktop.org XDG Trash.

    Canonicalizes symlinks on both the target and every root
    (``os.path.realpath``), then rejects the target when it does not exist,
    equals a root itself, or is not strictly inside at least one allowed
    root — which covers ``..`` traversal and symlink escapes. The item lands
    in ``<trash>/files/<unique_name>`` with a
    ``<trash>/info/<unique_name>.trashinfo`` sidecar::

        [Trash Info]
        Path=<percent-encoded original absolute path>
        DeletionDate=<YYYY-MM-DDTHH:MM:SS>

    ``trash_dir`` defaults to ``~/.local/share/Trash``. This never calls
    ``shutil.rmtree`` or ``os.unlink`` on the target — the only mutation is
    the move into the Trash.
    """
    canonical_target = Path(os.path.realpath(str(target)))
    if not canonical_target.exists():
        raise TargetMissingError(f"target does not exist: {canonical_target}")
    canonical_roots = [Path(os.path.realpath(str(root))) for root in allowed_roots]
    if any(canonical_target == root for root in canonical_roots):
        raise TargetIsAllowedRootError(
            f"target is an allowed root itself: {canonical_target}"
        )
    if not any(_is_strictly_inside(canonical_target, root) for root in canonical_roots):
        raise OutsideAllowedRootsError(
            f"target is outside the allowed roots: {canonical_target}"
        )

    trash = (
        Path(trash_dir)
        if trash_dir is not None
        else Path.home() / ".local" / "share" / "Trash"
    )
    files_dir = trash / "files"
    info_dir = trash / "info"
    files_dir.mkdir(parents=True, exist_ok=True)
    info_dir.mkdir(parents=True, exist_ok=True)

    base = canonical_target.name
    candidate = base
    suffix = 1
    while (files_dir / candidate).exists() or (info_dir / f"{candidate}.trashinfo").exists():
        candidate = f"{base}.{suffix}"
        suffix += 1
    destination = files_dir / candidate
    shutil.move(str(canonical_target), str(destination))

    deletion_date = (now or datetime.now()).strftime("%Y-%m-%dT%H:%M:%S")
    info = (
        "[Trash Info]\n"
        f"Path={quote(str(canonical_target), safe='/')}\n"
        f"DeletionDate={deletion_date}\n"
    )
    (info_dir / f"{candidate}.trashinfo").write_text(info, encoding="utf-8")
    return destination
