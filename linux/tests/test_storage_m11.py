"""Milestone 11 storage module tests: volume stats, days-until-full
regression math, smartctl JSON parsing (NVMe + SATA), bounded directory
sizing, cache scanning, and the XDG Trash mover — including its rejections
(missing target, root itself, outside root, ``..`` traversal, symlink escape,
sibling-prefix) and the guarantee that nothing is ever permanently deleted.

Pure stdlib, offline (ADR-0006). Fixtures mirror the Swift
``StorageModuleTests``. Imported from the submodule directly:
``argus_linux.modules.__init__`` is owned by another track, so this file does
not rely on its re-exports.
"""

from __future__ import annotations

import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote

from argus_linux.modules.storage import (
    KIND_DERIVED_DATA,
    KIND_GRADLE,
    KIND_HOMEBREW,
    KIND_NODE_MODULES,
    KIND_OTHER,
    OutsideAllowedRootsError,
    ReclaimableCacheItem,
    SmartHealthSummary,
    StorageSnapshot,
    TargetIsAllowedRootError,
    TargetMissingError,
    VolumeStatus,
    days_until_full,
    directory_size_bytes,
    get_volume_status,
    move_to_xdg_trash,
    parse_smartctl_json,
    scan_reclaimable_caches,
)

UTC = timezone.utc
T0 = datetime(2026, 1, 1, tzinfo=UTC)
DAY = timedelta(days=1)

NVME_JSON = (
    '{"device":{"name":"/dev/nvme0","type":"nvme"},'
    '"model_name":"Apple SSD AP0512R",'
    '"smart_status":{"passed":true},'
    '"nvme_smart_health_information_log":'
    '{"percentage_used":7,"temperature":310,"power_on_hours":12000}}'
)
SATA_JSON = (
    '{"device":{"name":"/dev/sda","type":"sat"},'
    '"model_name":"Samsung SSD 870",'
    '"smart_status":{"passed":false},'
    '"temperature":{"current":45},'
    '"power_on_time":{"hours":30000}}'
)


class DaysUntilFullTests(unittest.TestCase):
    def test_declining(self) -> None:
        history = [(T0, 1_000), (T0 + 10 * DAY, 500)]
        # Slope -50 bytes/day, latest 500 free → 10 days.
        self.assertEqual(days_until_full(history), 10.0)

    def test_multi_point_regression(self) -> None:
        history = [(T0, 900), (T0 + 5 * DAY, 600), (T0 + 10 * DAY, 300)]
        # Collinear points: slope -60/day, latest 300 free → 5 days.
        self.assertEqual(days_until_full(history), 5.0)

    def test_raw_seconds_timestamps(self) -> None:
        history = [(0, 1_000), (10 * 86_400, 500)]
        self.assertEqual(days_until_full(history), 10.0)

    def test_flat_is_none(self) -> None:
        self.assertIsNone(days_until_full([(T0, 500), (T0 + DAY, 500)]))

    def test_growing_is_none(self) -> None:
        self.assertIsNone(days_until_full([(T0, 500), (T0 + DAY, 800)]))

    def test_single_sample_is_none(self) -> None:
        self.assertIsNone(days_until_full([(T0, 500)]))
        self.assertIsNone(days_until_full([]))

    def test_zero_time_span_is_none(self) -> None:
        self.assertIsNone(days_until_full([(T0, 500), (T0, 400)]))

    def test_already_zero_is_zero(self) -> None:
        self.assertEqual(days_until_full([(T0, 100), (T0 + DAY, 0)]), 0.0)


class VolumeStatusTests(unittest.TestCase):
    def test_statvfs_reading(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            status = get_volume_status(tmp)
            self.assertEqual(status.mount_path, tmp)
            self.assertEqual(status.name, tmp)
            self.assertEqual(status.id, tmp)  # id defaults to mount_path
            self.assertGreater(status.total_bytes, 0)
            self.assertGreaterEqual(status.available_bytes, 0)
            self.assertGreaterEqual(status.used_bytes, 0)
            self.assertIsNone(status.free_days_forecast)

    def test_forecast_from_history(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            declining = [(T0, 1_000), (T0 + 10 * DAY, 500)]
            status = get_volume_status(tmp, free_bytes_history=declining)
            self.assertEqual(status.free_days_forecast, 10.0)
            flat = [(T0, 500), (T0 + DAY, 500)]
            self.assertIsNone(get_volume_status(tmp, free_bytes_history=flat).free_days_forecast)


class SmartctlParserTests(unittest.TestCase):
    def test_nvme(self) -> None:
        summaries = parse_smartctl_json(NVME_JSON)
        self.assertEqual(len(summaries), 1)
        summary = summaries[0]
        self.assertEqual(summary.device_name, "/dev/nvme0")
        self.assertEqual(summary.id, "/dev/nvme0")
        self.assertEqual(summary.wear_percent, 7.0)
        self.assertEqual(summary.power_on_hours, 12_000)
        self.assertEqual(summary.status, "ok")
        # 310 K → 36.85 °C.
        self.assertAlmostEqual(summary.temperature_c or -1, 36.85, places=2)

    def test_sata(self) -> None:
        summaries = parse_smartctl_json(SATA_JSON)
        self.assertEqual(len(summaries), 1)
        summary = summaries[0]
        self.assertEqual(summary.device_name, "/dev/sda")
        self.assertIsNone(summary.wear_percent)  # SATA reports no wear indicator
        self.assertEqual(summary.temperature_c, 45.0)
        self.assertEqual(summary.power_on_hours, 30_000)
        self.assertEqual(summary.status, "fail")

    def test_devices_array_and_bytes_payload(self) -> None:
        payload = '{"devices":[' + NVME_JSON + "," + SATA_JSON + "]}"
        summaries = parse_smartctl_json(payload.encode("utf-8"))
        self.assertEqual(len(summaries), 2)
        names = [summary.device_name for summary in summaries]
        self.assertIn("/dev/nvme0", names)
        self.assertIn("/dev/sda", names)

    def test_top_level_array(self) -> None:
        summaries = parse_smartctl_json("[" + NVME_JSON + "]")
        self.assertEqual(len(summaries), 1)

    def test_malformed_input_never_raises(self) -> None:
        self.assertEqual(parse_smartctl_json("not json at all"), [])
        self.assertEqual(parse_smartctl_json("{}"), [])
        self.assertEqual(parse_smartctl_json("[1,2,3]"), [])
        self.assertEqual(parse_smartctl_json(b""), [])


class DirectorySizeTests(unittest.TestCase):
    def test_sums_regular_files_and_skips_symlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("a.bin", "b.bin", "c.bin"):
                (root / name).write_bytes(b"\0" * 100)
            sub = root / "sub"
            sub.mkdir()
            for name in ("d.bin", "e.bin"):
                (sub / name).write_bytes(b"\0" * 50)
            # A file symlink and a directory symlink — both skipped.
            os.symlink(root / "a.bin", root / "link.bin")
            os.symlink(sub, root / "dirLink", target_is_directory=True)
            self.assertEqual(directory_size_bytes(root), 400)  # 3×100 + 2×50

    def test_respects_max_entries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for index in range(5):
                (root / f"file{index}.bin").write_bytes(b"\0" * 100)
            # Flat directory of equal-size files: any 2 entries sum to 200.
            self.assertEqual(directory_size_bytes(root, max_entries=2), 200)
            self.assertEqual(directory_size_bytes(root), 500)
            self.assertEqual(directory_size_bytes(root / "missing"), 0)


class ScanReclaimableCachesTests(unittest.TestCase):
    def test_scan_skips_empty_and_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            derived = root / "DerivedData"
            derived.mkdir()
            (derived / "cache.bin").write_bytes(b"\0" * 128)
            empty = root / "Homebrew"
            empty.mkdir()
            candidates = [
                ("Xcode DerivedData", KIND_DERIVED_DATA, derived),
                ("Homebrew Cache", KIND_HOMEBREW, empty),
                ("Gradle Cache", KIND_GRADLE, root / "missing"),
            ]
            items = scan_reclaimable_caches(candidates)
            self.assertEqual(len(items), 1)
            item = items[0]
            self.assertEqual(item.name, "Xcode DerivedData")
            self.assertEqual(item.kind, KIND_DERIVED_DATA)
            self.assertEqual(item.size_bytes, 128)
            self.assertEqual(item.path, str(derived))
            self.assertEqual(item.id, str(derived))  # id defaults to path


class ModelTests(unittest.TestCase):
    def test_id_defaults(self) -> None:
        volume = VolumeStatus(
            name="Data", mount_path="/Volumes/Data",
            total_bytes=1, available_bytes=1, used_bytes=0,
        )
        self.assertEqual(volume.id, "/Volumes/Data")
        smart = SmartHealthSummary(device_name="/dev/disk0", status="ok")
        self.assertEqual(smart.id, "/dev/disk0")
        cache = ReclaimableCacheItem(
            name="Cache", path="/fake/cache", kind=KIND_OTHER, size_bytes=1
        )
        self.assertEqual(cache.id, "/fake/cache")

    def test_kind_wire_values(self) -> None:
        self.assertEqual(KIND_DERIVED_DATA, "derivedData")
        self.assertEqual(KIND_NODE_MODULES, "nodeModules")
        self.assertEqual(KIND_OTHER, "other")

    def test_snapshot_shape(self) -> None:
        snapshot = StorageSnapshot(
            timestamp=T0,
            volumes=[
                VolumeStatus(
                    name="Macintosh HD", mount_path="/",
                    total_bytes=1_000, available_bytes=400, used_bytes=600,
                    free_days_forecast=12.5,
                )
            ],
            smart=[SmartHealthSummary(device_name="/dev/disk0", status="ok", wear_percent=7.0)],
            caches=[
                ReclaimableCacheItem(
                    name="Xcode DerivedData", path="/fake/DerivedData",
                    kind=KIND_DERIVED_DATA, size_bytes=1_000,
                )
            ],
            total_reclaimable_bytes=1_000,
            status="ok",
            summary="1 volume · 1000 B reclaimable",
        )
        self.assertEqual(snapshot.total_reclaimable_bytes, 1_000)
        self.assertEqual(snapshot.volumes[0].free_days_forecast, 12.5)
        self.assertEqual(snapshot.caches[0].kind, "derivedData")


class MoveToXDGTrashTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.tmp = Path(self._tmp.name)
        self.root = self.tmp / "root"
        self.trash = self.tmp / "trash"
        self.root.mkdir()
        self.trash.mkdir()

    def _make_cache(self, name: str = "DerivedData", parent: Path | None = None) -> Path:
        cache = (parent or self.root) / name
        cache.mkdir(parents=True)
        (cache / "file.txt").write_text("payload")
        return cache

    def test_moves_into_files_and_writes_trashinfo(self) -> None:
        cache = self._make_cache()
        canonical_cache = Path(os.path.realpath(str(cache)))
        now = datetime(2026, 1, 2, 3, 4, 5)
        destination = move_to_xdg_trash(cache, [self.root], trash_dir=self.trash, now=now)

        self.assertEqual(destination, self.trash / "files" / "DerivedData")
        self.assertFalse(cache.exists())
        self.assertEqual((destination / "file.txt").read_text(), "payload")

        info_path = self.trash / "info" / "DerivedData.trashinfo"
        self.assertTrue(info_path.exists())
        info = info_path.read_text()
        self.assertIn("[Trash Info]", info)
        self.assertIn(f"Path={quote(str(canonical_cache), safe='/')}", info)
        self.assertIn("DeletionDate=2026-01-02T03:04:05", info)

    def test_unique_name_on_collision(self) -> None:
        first = self._make_cache()
        move_to_xdg_trash(first, [self.root], trash_dir=self.trash)
        second = self._make_cache()  # same name, recreated
        destination = move_to_xdg_trash(second, [self.root], trash_dir=self.trash)
        self.assertEqual(destination, self.trash / "files" / "DerivedData.1")
        self.assertTrue((self.trash / "info" / "DerivedData.1.trashinfo").exists())
        # Both trashes keep their payload — nothing was overwritten or deleted.
        self.assertEqual((self.trash / "files" / "DerivedData" / "file.txt").read_text(), "payload")
        self.assertEqual((destination / "file.txt").read_text(), "payload")

    def test_percent_encodes_path_in_trashinfo(self) -> None:
        cache = self._make_cache(name="My Cache")
        move_to_xdg_trash(cache, [self.root], trash_dir=self.trash)
        info = (self.trash / "info" / "My Cache.trashinfo").read_text()
        self.assertIn("My%20Cache", info)

    def test_in_root_symlink_alias_moves_canonical_target(self) -> None:
        real_cache = self._make_cache(name="realCache")
        alias = self.root / "alias"
        os.symlink(real_cache, alias, target_is_directory=True)
        destination = move_to_xdg_trash(alias, [self.root], trash_dir=self.trash)
        self.assertEqual(destination, self.trash / "files" / "realCache")
        self.assertFalse(real_cache.exists())
        self.assertEqual((destination / "file.txt").read_text(), "payload")

    def test_rejects_missing_target(self) -> None:
        with self.assertRaises(TargetMissingError):
            move_to_xdg_trash(self.root / "nope", [self.root], trash_dir=self.trash)

    def test_rejects_root_itself(self) -> None:
        with self.assertRaises(TargetIsAllowedRootError):
            move_to_xdg_trash(self.root, [self.root], trash_dir=self.trash)
        self.assertTrue(self.root.exists())

    def test_rejects_outside_root(self) -> None:
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / "file.txt").write_text("precious")
        with self.assertRaises(OutsideAllowedRootsError):
            move_to_xdg_trash(outside, [self.root], trash_dir=self.trash)
        self.assertEqual((outside / "file.txt").read_text(), "precious")

    def test_rejects_traversal(self) -> None:
        outside = self.tmp / "outside"
        outside.mkdir()
        traversal = str(self.root) + "/../outside"
        with self.assertRaises(OutsideAllowedRootsError):
            move_to_xdg_trash(traversal, [self.root], trash_dir=self.trash)
        self.assertTrue(outside.exists())

    def test_rejects_symlink_escape(self) -> None:
        outside = self.tmp / "outside"
        outside.mkdir()
        (outside / "file.txt").write_text("precious")
        escape = self.root / "escape"
        os.symlink(outside, escape, target_is_directory=True)
        with self.assertRaises(OutsideAllowedRootsError):
            move_to_xdg_trash(escape, [self.root], trash_dir=self.trash)
        # The escape target is untouched — nothing was moved or deleted.
        self.assertEqual((outside / "file.txt").read_text(), "precious")
        self.assertTrue(escape.is_symlink())

    def test_rejects_sibling_prefix(self) -> None:
        # "/root-other/cache" must not match a root of "/root" — containment
        # is path-component aware, not a bare string prefix.
        sibling = self.tmp / "root-other" / "cache"
        sibling.mkdir(parents=True)
        with self.assertRaises(OutsideAllowedRootsError):
            move_to_xdg_trash(sibling, [self.root], trash_dir=self.trash)
        self.assertTrue(sibling.exists())


if __name__ == "__main__":
    unittest.main()
