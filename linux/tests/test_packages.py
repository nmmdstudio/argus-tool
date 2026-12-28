"""Outdated-package parser tests (pacman + apt)."""

import os
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from argus_linux.packages import (
    check_outdated_packages,
    detect_package_manager,
    parse_apt_updates,
    parse_arch_updates,
)
from argus_linux import packages as packages_module


ARCH_OUTPUT = """\
linux 6.6.1-1 -> 6.6.2-1
firefox 121.0-1 -> 122.0-1
warning: could not resolve some hosts
core/vim 9.0.1-1 -> 9.1.0-1

not a transition
"""

APT_OUTPUT = """\
Listing...
curl/noble-updates 8.5.0-2ubuntu10.6 amd64 [upgradable from: 8.5.0-2ubuntu10.4]
nginx/stable 1.24.0-2 amd64 [upgradable from: 1.24.0-1]
somepkg/noble 1.0.0 amd64
"""


class ArchUpdateParsingTests(unittest.TestCase):
    def test_parses_checkupdates_and_pacman_qu(self) -> None:
        entries = parse_arch_updates(ARCH_OUTPUT)
        self.assertEqual(len(entries), 3)
        self.assertEqual(entries[0].name, "linux")
        self.assertEqual(entries[0].installed_version, "6.6.1-1")
        self.assertEqual(entries[0].current_version, "6.6.2-1")
        self.assertEqual(entries[0].manager, "pacman")
        self.assertEqual(entries[1].name, "firefox")
        # "repo/pkg" prefixes are stripped to the bare package name.
        self.assertEqual(entries[2].name, "vim")
        for entry in entries:
            self.assertEqual(entry.manager, "pacman")


class AptUpdateParsingTests(unittest.TestCase):
    def test_parses_apt_list_upgradable(self) -> None:
        entries = parse_apt_updates(APT_OUTPUT)
        self.assertEqual(len(entries), 2)
        self.assertEqual(entries[0].name, "curl")
        self.assertEqual(entries[0].installed_version, "8.5.0-2ubuntu10.4")
        self.assertEqual(entries[0].current_version, "8.5.0-2ubuntu10.6")
        self.assertEqual(entries[0].manager, "apt")
        self.assertEqual(entries[1].name, "nginx")
        self.assertEqual(entries[1].installed_version, "1.24.0-1")
        self.assertEqual(entries[1].current_version, "1.24.0-2")


class DetectPackageManagerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.saved_path = os.environ.get("PATH")
        self.tmp = tempfile.mkdtemp()

    def tearDown(self) -> None:
        if self.saved_path is not None:
            os.environ["PATH"] = self.saved_path
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _fake_bin(self, name: str) -> None:
        path = Path(self.tmp) / name
        path.write_text("#!/bin/sh\n")
        path.chmod(0o755)

    def test_none_without_distro_cli(self) -> None:
        os.environ["PATH"] = self.tmp
        self.assertIsNone(detect_package_manager())

    def test_pacman_preferred(self) -> None:
        os.environ["PATH"] = self.tmp
        self._fake_bin("checkupdates")
        self.assertEqual(detect_package_manager(), "pacman")

    def test_apt_when_no_pacman(self) -> None:
        os.environ["PATH"] = self.tmp
        self._fake_bin("apt")
        self.assertEqual(detect_package_manager(), "apt")


class CheckOutdatedPackagesTests(unittest.TestCase):
    def test_returns_empty_without_a_package_manager(self) -> None:
        import asyncio

        with mock.patch.object(packages_module, "detect_package_manager", return_value=None):
            self.assertEqual(asyncio.run(check_outdated_packages()), [])

    def test_never_raises_on_subprocess_failure(self) -> None:
        import asyncio

        async def explode() -> None:
            raise RuntimeError("boom")

        with mock.patch.object(
            packages_module, "detect_package_manager", return_value="pacman"
        ), mock.patch.object(packages_module, "_run_capture", side_effect=explode):
            self.assertEqual(asyncio.run(check_outdated_packages()), [])


if __name__ == "__main__":
    unittest.main()
