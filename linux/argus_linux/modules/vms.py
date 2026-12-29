"""VMs module — local VM inventory parsers (Milestone 10, ADR-0007).

Pure stdlib, offline, read-only: parsers take CLI payloads in and return
values out (ADR-0006 injectable-fixture discipline), so the whole module is
unit-testable on any POSIX host. Mirrors the Swift ``VMsModule`` parsers
(``macos/Packages/ArgusCore/Sources/ArgusCore/Modules/VMsModule.swift``).

Providers parsed here: Lima (``limactl list --json``), Colima
(``colima status -j``), Multipass (``multipass list --format json``) and
libvirt (``virsh list --all``). Provider labels are display strings; the
Swift ``VMProviderKind`` enum is the closed cross-platform set and does not
include libvirt, so Linux keeps its own label for it.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any, List, Optional

PROVIDER_LIMA = "Lima"
PROVIDER_COLIMA = "Colima"
PROVIDER_MULTIPASS = "Multipass"
PROVIDER_LIBVIRT = "Libvirt"


@dataclass(frozen=True)
class VMSummary:
    """One VM (mirrors Swift ``VMSummary``).

    ``id`` is the provider-native identity: the name for Lima/Colima/
    Multipass/libvirt (those CLIs take the name as the target argument).
    ``state`` is one of "running" | "stopped" | "paused" | "suspended" |
    "unknown" — unrecognized provider words are never guessed.
    """

    id: str
    name: str
    provider: str
    state: str
    cpus: Optional[int] = None
    memory_bytes: Optional[int] = None
    disk_bytes: Optional[int] = None
    address: Optional[str] = None


_VM_STATES = {
    "running": "running",
    "stopped": "stopped",
    "paused": "paused",
    "suspended": "suspended",
}


def _vm_state(raw: Any) -> str:
    """Provider status word -> coarse state; unrecognized is "unknown"."""
    if not isinstance(raw, str):
        return "unknown"
    return _VM_STATES.get(raw.strip().lower(), "unknown")


def _as_int(value: Any) -> Optional[int]:
    """JSON number -> int, rejecting bools and non-integral floats."""
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float) and value.is_integer():
        return int(value)
    return None


# -- Lima -----------------------------------------------------------------------


def _lima_entry(entry: Any) -> Optional[VMSummary]:
    if not isinstance(entry, dict):
        return None
    name = entry.get("name")
    if not isinstance(name, str) or not name:
        return None
    return VMSummary(
        id=name,
        name=name,
        provider=PROVIDER_LIMA,
        state=_vm_state(entry.get("status")),
        cpus=_as_int(entry.get("cpus")),
        memory_bytes=_as_int(entry.get("memory")),
        disk_bytes=_as_int(entry.get("disk")),
    )


def parse_limactl_list(text: str) -> List[VMSummary]:
    """``limactl list --json`` — accepts NDJSON (one object per line) and a
    single JSON array. Lima's name is its identity and its CLI target.
    Malformed lines are skipped, never raised."""
    stripped = text.strip()
    if not stripped:
        return []
    if stripped.startswith("["):
        try:
            array = json.loads(stripped)
        except json.JSONDecodeError:
            return []
        if not isinstance(array, list):
            return []
        return [vm for vm in (_lima_entry(item) for item in array) if vm is not None]
    vms: List[VMSummary] = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        vm = _lima_entry(entry)
        if vm is not None:
            vms.append(vm)
    return vms


# -- Colima ---------------------------------------------------------------------


def parse_colima_status(payload: Any) -> List[VMSummary]:
    """``colima status -j`` (already-parsed JSON) -> at most one VM.

    Colima runs a single VM per profile, reported here as "colima"; anything
    that is not running counts as stopped. Non-dict payloads and empty
    objects yield no VMs."""
    if not isinstance(payload, dict):
        return []
    runtime = payload.get("runtime") or payload.get("status")
    has_stats = any(key in payload for key in ("cpu", "memory", "disk"))
    if runtime is None and not has_stats:
        return []
    is_running = isinstance(runtime, str) and runtime.strip().lower() == "running"
    return [
        VMSummary(
            id="colima",
            name="colima",
            provider=PROVIDER_COLIMA,
            state="running" if is_running else "stopped",
            cpus=_as_int(payload.get("cpu")),
            memory_bytes=_as_int(payload.get("memory")),
            disk_bytes=_as_int(payload.get("disk")),
        )
    ]


# -- Multipass ------------------------------------------------------------------


def parse_multipass_list(payload: Any) -> List[VMSummary]:
    """``multipass list --format json`` (already-parsed JSON) —
    ``{list: [{name, state, ipv4, ...}]}``. The first non-empty ``ipv4``
    entry is the address; rows without a name are skipped."""
    if not isinstance(payload, dict):
        return []
    entries = payload.get("list")
    if not isinstance(entries, list):
        return []
    vms: List[VMSummary] = []
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        name = entry.get("name")
        if not isinstance(name, str) or not name:
            continue
        address: Optional[str] = None
        ipv4 = entry.get("ipv4")
        if isinstance(ipv4, list):
            address = next(
                (ip for ip in ipv4 if isinstance(ip, str) and ip),
                None,
            )
        vms.append(
            VMSummary(
                id=name,
                name=name,
                provider=PROVIDER_MULTIPASS,
                state=_vm_state(entry.get("state")),
                address=address,
            )
        )
    return vms


# -- libvirt (virsh) ------------------------------------------------------------

_VIRSH_HEADER = re.compile(r"^\s*Id\s+Name\s+State\s*$")
_VIRSH_STATES = {
    "running": "running",
    "shut off": "stopped",
    "paused": "paused",
    "pmsuspended": "suspended",
}


def parse_virsh_list(text: str) -> List[VMSummary]:
    """``virsh list --all`` table -> VMSummary rows (provider "Libvirt").

    Skips the header and the dash separator; columns are separated by runs of
    2+ spaces so names containing single spaces survive. The numeric Id column
    is not stable (it is "-" for inactive domains), so the name is the id.
    State words virsh uses ("shut off", "pmsuspended") are mapped onto the
    coarse states; anything else is "unknown"."""
    vms: List[VMSummary] = []
    for line in text.splitlines():
        stripped = line.strip()
        # Skip the header and the all-dash separator — but NOT rows whose Id
        # column is "-" (inactive domains), which also start with a dash.
        if not stripped or re.fullmatch(r"-+", stripped) or _VIRSH_HEADER.match(stripped):
            continue
        parts = re.split(r"\s{2,}", stripped)
        if len(parts) < 3:
            continue
        name = " ".join(parts[1:-1]).strip()
        if not name:
            continue
        state_raw = parts[-1].strip().lower()
        vms.append(
            VMSummary(
                id=name,
                name=name,
                provider=PROVIDER_LIBVIRT,
                state=_VIRSH_STATES.get(state_raw, "unknown"),
            )
        )
    return vms
