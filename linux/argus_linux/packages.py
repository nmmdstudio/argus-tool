"""Outdated-package checks for pacman (Arch) and apt (Debian/Ubuntu).

Parsing is pure and fixture-tested; only :func:`check_outdated_packages`
touches the system, via the distro's own CLIs (no private library APIs).
"""
from __future__ import annotations

import asyncio
import shutil
from typing import List, Optional

from argus_linux.models import OutdatedPackage


def parse_arch_updates(output: str) -> List[OutdatedPackage]:
    """Parse ``checkupdates`` / ``pacman -Qu`` lines: ``pkg 1.0.0-1 -> 1.1.0-1``.

    Tolerates ``repo/pkg``-prefixed names and skips anything without a
    ``->`` transition.
    """
    packages: List[OutdatedPackage] = []
    for line in output.splitlines():
        line = line.strip()
        if not line or "->" not in line:
            continue
        left, _, right = line.partition("->")
        left_fields = left.split()
        right_fields = right.split()
        if len(left_fields) < 2 or not right_fields:
            continue
        name = left_fields[0].rsplit("/", 1)[-1]  # strip "repo/" prefix if present
        installed_version = left_fields[-1]
        current_version = right_fields[0]
        packages.append(
            OutdatedPackage(
                name=name,
                installed_version=installed_version,
                current_version=current_version,
                manager="pacman",
            )
        )
    return packages


def parse_apt_updates(output: str) -> List[OutdatedPackage]:
    """Parse ``apt list --upgradable`` output lines.

    Example row::

        curl/noble-updates 8.5.0-2ubuntu10.6 amd64 [upgradable from: 8.5.0-2ubuntu10.4]
    """
    packages: List[OutdatedPackage] = []
    for line in output.splitlines():
        line = line.strip()
        if not line or line.startswith("Listing"):
            continue
        if "upgradable" not in line:
            continue
        installed_version = ""
        head, _, bracket = line.partition("[")
        if bracket:
            _, separator, tail = bracket.partition("from:")
            if separator:
                installed_version = tail.split("]")[0].strip()
        fields = head.split()
        if len(fields) < 2:
            continue
        name = fields[0].split("/", 1)[0]
        current_version = fields[1]
        packages.append(
            OutdatedPackage(
                name=name,
                installed_version=installed_version,
                current_version=current_version,
                manager="apt",
            )
        )
    return packages


def detect_package_manager() -> Optional[str]:
    """``"pacman"``, ``"apt"``, or ``None`` — whichever distro CLI is on PATH."""
    if shutil.which("checkupdates") or shutil.which("pacman"):
        return "pacman"
    if shutil.which("apt") or shutil.which("apt-get"):
        return "apt"
    return None


async def _run_capture(*argv: str) -> Optional[str]:
    try:
        process = await asyncio.create_subprocess_exec(
            *argv,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
        )
    except OSError:
        return None
    stdout, _ = await process.communicate()
    if process.returncode != 0:
        return None
    return stdout.decode("utf-8", errors="replace")


async def check_outdated_packages() -> List[OutdatedPackage]:
    """Run the detected distro's update check; never raises (returns [] on failure)."""
    manager = detect_package_manager()
    if manager is None:
        return []
    try:
        if manager == "pacman":
            output = await _run_capture("checkupdates")
            if output is None:
                output = await _run_capture("pacman", "-Qu")
            return parse_arch_updates(output or "")
        output = await _run_capture("apt", "list", "--upgradable")
        return parse_apt_updates(output or "")
    except Exception:
        return []
