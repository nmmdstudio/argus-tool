"""Listening-socket scanning, port→project resolution, and safe termination.

Pure parsers over ``/proc/net/tcp{,6}`` / ``udp{,6}`` plus the ``/proc/<pid>``
directory tree (ADR-0004 strategy: no ``lsof``/``ss`` subprocesses). All
paths are injectable for fixture-based tests on any POSIX host.
"""
from __future__ import annotations

import os
import re
import signal
from dataclasses import dataclass
from enum import Enum
from pathlib import Path
from typing import Dict, List, Optional

from argus_linux.models import PortEntry

# Manifests that label a directory as a "project", nearest-ancestor wins.
MANIFEST_NAMES = (".git", "Package.swift", "package.json", "Cargo.toml", "pyproject.toml")

# Critical daemons that must never be killed without explicit confirmation
# (Linux mirror of the macOS PortMonitor list, ARCHITECTURE.md §7).
CRITICAL_DAEMONS = frozenset(
    {
        "systemd",
        "init",
        "gnome-shell",
        "kwin_wayland",
        "Xorg",
        "sshd",
        "NetworkManager",
        "dbus-daemon",
        "pipewire",
        "argus",
    }
)

_TCP_LISTEN_STATE = "0A"
_CARD_NAME_RE = re.compile(r"^card\d+$")
_SOCKET_TARGET_RE = re.compile(r"^socket:\[(\d+)\]$")


class TerminationDecision(str, Enum):
    ALLOWED = "allowed"
    REQUIRES_CONFIRMATION = "requires_confirmation"
    BLOCKED = "blocked"


@dataclass(frozen=True)
class ListeningSocket:
    """One parsed socket row from /proc/net/(tcp|udp)(6)."""

    transport: str  # "tcp" | "udp"
    local_address: str  # canonical IPv4/IPv6 text form
    port: int
    state: str
    uid: int
    inode: int


def _hex_to_ipv4(hex_address: str) -> str:
    value = int(hex_address, 16)
    octets = [(value >> (8 * index)) & 0xFF for index in range(4)]
    return ".".join(str(octet) for octet in octets)


def _hex_to_ipv6(hex_address: str) -> str:
    import ipaddress

    raw = bytearray()
    for offset in range(0, 32, 8):
        word = int(hex_address[offset : offset + 8], 16)
        raw.extend((word >> (8 * index)) & 0xFF for index in range(4))
    return str(ipaddress.IPv6Address(bytes(raw)))


def _parse_local_address(local: str, family: int) -> str:
    hex_address, _, hex_port = local.partition(":")
    if family == 4:
        address = _hex_to_ipv4(hex_address)
    else:
        address = _hex_to_ipv6(hex_address)
    return address


def parse_proc_net_table(path: Path, transport: str, family: int = 4) -> List[ListeningSocket]:
    """Parse one ``/proc/net/{tcp,tcp6,udp,udp6}`` table.

    TCP rows are kept only in LISTEN state (``0A``); UDP rows only when a
    local port is bound (``port > 0``).
    """
    sockets: List[ListeningSocket] = []
    try:
        lines = path.read_text().splitlines()
    except OSError:
        return sockets

    for line in lines[1:]:  # first line is the column header
        parts = line.split()
        if len(parts) < 10:
            continue
        try:
            hex_port = parts[1].partition(":")[2]
            port = int(hex_port, 16)
            inode = int(parts[9])
            uid = int(parts[7])
        except ValueError:
            continue

        state = parts[3]
        if transport == "tcp" and state != _TCP_LISTEN_STATE:
            continue
        if transport == "udp" and port == 0:
            continue

        try:
            address = _parse_local_address(parts[1], family)
        except ValueError:
            continue
        sockets.append(
            ListeningSocket(
                transport=transport,
                local_address=address,
                port=port,
                state=state,
                uid=uid,
                inode=inode,
            )
        )
    return sockets


def list_listening_sockets(proc_root: Path = Path("/proc")) -> List[ListeningSocket]:
    """All listening TCP + bound UDP sockets, IPv4 and IPv6, sorted by port."""
    root = Path(proc_root)
    sockets: List[ListeningSocket] = []
    sockets += parse_proc_net_table(root / "net" / "tcp", "tcp", family=4)
    sockets += parse_proc_net_table(root / "net" / "tcp6", "tcp", family=6)
    sockets += parse_proc_net_table(root / "net" / "udp", "udp", family=4)
    sockets += parse_proc_net_table(root / "net" / "udp6", "udp", family=6)
    sockets.sort(key=lambda socket: (socket.port, socket.transport, socket.inode))
    return sockets


def inode_to_pids(proc_root: Path = Path("/proc")) -> Dict[int, int]:
    """Map socket inodes → owning PID via ``/proc/<pid>/fd/*`` symlink targets.

    Sockets owned by other users (or the kernel) are silently skipped — the
    corresponding rows surface as unmapped in :func:`list_ports`.
    """
    root = Path(proc_root)
    mapping: Dict[int, int] = {}
    try:
        pid_dirs = sorted(
            (entry for entry in root.iterdir() if entry.name.isdigit()),
            key=lambda entry: int(entry.name),
        )
    except OSError:
        return mapping

    for pid_dir in pid_dirs:
        pid = int(pid_dir.name)
        try:
            fd_entries = list((pid_dir / "fd").iterdir())
        except OSError:
            continue  # zombie, exited, or another user's process
        for fd_path in fd_entries:
            try:
                target = os.readlink(str(fd_path))
            except OSError:
                continue
            match = _SOCKET_TARGET_RE.match(target)
            if not match:
                continue
            inode = int(match.group(1))
            if inode not in mapping:
                mapping[inode] = pid
    return mapping


def comm_for_pid(pid: int, proc_root: Path = Path("/proc")) -> Optional[str]:
    try:
        return ((Path(proc_root) / str(pid) / "comm").read_text()).strip()
    except OSError:
        return None


def cwd_for_pid(pid: int, proc_root: Path = Path("/proc")) -> Optional[Path]:
    try:
        return Path(os.readlink(str(Path(proc_root) / str(pid) / "cwd")))
    except OSError:
        return None


def owner_uid_for_pid(pid: int, proc_root: Path = Path("/proc")) -> Optional[int]:
    """Real UID from ``/proc/<pid>/status`` (None when unknown/other-user)."""
    try:
        text = (Path(proc_root) / str(pid) / "status").read_text()
    except OSError:
        return None
    for line in text.splitlines():
        key, separator, rest = line.partition(":")
        if separator and key.strip() == "Uid":
            fields = rest.split()
            if fields:
                try:
                    return int(fields[0])
                except ValueError:
                    return None
    return None


def resolve_project_name(cwd: Path, max_depth: int = 12) -> Optional[str]:
    """Walk up from ``cwd`` to the nearest project manifest; return its directory name.

    Checks all manifests at each level (nearest level wins; ADR-0004).
    """
    current = Path(cwd)
    for _ in range(max(max_depth, 1)):
        for manifest in MANIFEST_NAMES:
            if (current / manifest).exists():
                return current.name or None
        parent = current.parent
        if parent == current:
            break
        current = parent
    return None


def list_ports(proc_root: Path = Path("/proc"), with_projects: bool = True) -> List[PortEntry]:
    """Listening sockets enriched with PID, process name, and project label."""
    sockets = list_listening_sockets(proc_root)
    inode_map = inode_to_pids(proc_root)
    entries: List[PortEntry] = []
    for socket in sockets:
        pid = inode_map.get(socket.inode, -1)
        process_name = comm_for_pid(pid, proc_root) if pid > 0 else None
        project: Optional[str] = None
        if pid > 0 and with_projects:
            cwd = cwd_for_pid(pid, proc_root)
            if cwd is not None:
                project = resolve_project_name(cwd)
        entries.append(
            PortEntry(
                port=socket.port,
                transport=socket.transport,
                pid=pid,
                process_name=process_name or "unknown",
                project=project,
            )
        )
    return entries


def evaluate_termination(
    pid: int,
    process_name: str,
    owner_uid: Optional[int],
    current_uid: Optional[int] = None,
    self_pid: Optional[int] = None,
) -> TerminationDecision:
    """Safety model from ARCHITECTURE.md §7: user-owned processes only.

    Blocks PID <= 1 (kernel/init), the tool's own PID, and sockets/processes
    with unknown or other-user ownership; critical daemons require explicit
    confirmation; everything else (typically dev servers) is allowed.
    """
    if current_uid is None:
        current_uid = os.getuid()
    if self_pid is None:
        self_pid = os.getpid()

    if pid <= 1 or pid == self_pid:
        return TerminationDecision.BLOCKED
    if owner_uid is None or owner_uid < 0:
        return TerminationDecision.BLOCKED  # unknown owner
    if owner_uid != current_uid:
        return TerminationDecision.BLOCKED  # another user's process
    if process_name in CRITICAL_DAEMONS:
        return TerminationDecision.REQUIRES_CONFIRMATION
    return TerminationDecision.ALLOWED


def terminate_process(
    pid: int,
    process_name: str,
    allow_confirmed_system: bool = False,
    *,
    owner_uid: Optional[int] = None,
    current_uid: Optional[int] = None,
    self_pid: Optional[int] = None,
    proc_root: Path = Path("/proc"),
) -> TerminationDecision:
    """SIGTERM a process after the termination guards pass (ADR-0004/§7 rules)."""
    if owner_uid is None:
        owner_uid = owner_uid_for_pid(pid, proc_root)
    decision = evaluate_termination(pid, process_name, owner_uid, current_uid, self_pid)

    if decision == TerminationDecision.BLOCKED:
        raise PermissionError(f"blocked from terminating pid {pid} ({process_name})")
    if decision == TerminationDecision.REQUIRES_CONFIRMATION and not allow_confirmed_system:
        raise PermissionError(
            f"terminating {process_name} (pid {pid}) requires explicit confirmation"
        )

    os.kill(pid, signal.SIGTERM)
    return decision
