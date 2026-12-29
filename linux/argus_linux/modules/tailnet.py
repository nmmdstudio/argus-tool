"""Tailscale tailnet module — Linux mirror of the Swift ``TailnetModule``
parsers and helpers (Milestone 10, ARCHITECTURE.md §10).

Pure stdlib, zero network I/O: status/ping payloads in, values out (ADR-0006
injectable-fixture discipline). Wire strings match the Swift
``TailnetConnectionPath`` raw values exactly ("direct" / "derp" /
"offline" / "self"); the CLI/UDP wiring lands with the collector track.
"""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Dict, Iterable, List, Optional, Set, Tuple

# -- connection paths (wire strings; mirror TailnetConnectionPath) ---------------

PATH_DIRECT = "direct"
PATH_DERP = "derp"
PATH_OFFLINE = "offline"
PATH_SELF = "self"

# Tailscale's zero time value means "no key expiry".
_ZERO_TIME = "0001-01-01T00:00:00Z"

_DERP_PING = re.compile(r"via DERP\(([^)]+)\) in ([0-9.]+)ms")
_DIRECT_PING = re.compile(r"via (\S+) in ([0-9.]+)ms")

_MAC_GROUP = re.compile(r"^[0-9A-Fa-f]{2}$")


# -- value types (mirror TailnetModels.swift) -------------------------------------


@dataclass(frozen=True)
class TailnetPeer:
    """One tailnet peer. ``id`` is the node public key that keys the status
    ``Peer`` map (stable identity across restarts and CLI versions)."""

    id: str
    host_name: str
    dns_name: str  # MagicDNS name, trailing dot trimmed
    os: str
    tailscale_ips: Tuple[str, ...] = ()
    is_online: bool = False
    is_self: bool = False
    is_exit_node: bool = False
    is_exit_node_option: bool = False
    path: str = PATH_OFFLINE
    relay_region: Optional[str] = None
    latency_ms: Optional[float] = None
    key_expiry: Optional[datetime] = None
    has_argus: bool = False


@dataclass(frozen=True)
class TailnetSnapshot:
    """One point-in-time reading of the tailnet; counts are over ``peers``
    (the self node is never counted)."""

    timestamp: datetime
    backend_state: str
    tailnet_name: Optional[str] = None
    self_node: Optional[TailnetPeer] = None
    peers: Tuple[TailnetPeer, ...] = ()
    online_count: int = 0
    direct_count: int = 0
    derp_count: int = 0


# -- date parsing -------------------------------------------------------------------


def _parse_rfc3339(value: object) -> Optional[datetime]:
    """RFC 3339 with optional fractional seconds; nil for nil/empty and
    Tailscale's zero value. Python 3.9's ``fromisoformat`` needs an explicit
    UTC offset instead of ``Z``."""
    if not isinstance(value, str) or not value or value == _ZERO_TIME:
        return None
    text = value[:-1] + "+00:00" if value.endswith("Z") else value
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


# -- status parsing ------------------------------------------------------------------


def parse_status_json(
    payload: Dict[str, object],
    paired_host_ips: Optional[Iterable[str]] = None,
    timestamp: Optional[datetime] = None,
) -> TailnetSnapshot:
    """``tailscale status --json`` payload -> TailnetSnapshot.

    Mirrors the Swift parser: ``has_argus`` marks peers whose IPs intersect
    ``paired_host_ips``; offline peers are "offline", online peers with a
    non-empty ``CurAddr`` are "direct", other online peers with a ``Relay``
    are "derp" (an online peer with neither falls back to "offline" — no
    observable path is never invented); the zero key expiry parses as None;
    trailing dots are trimmed from ``DNSName``. Peers come back sorted by
    host name.
    """
    paired = set(paired_host_ips or ())
    peers: List[TailnetPeer] = []
    for node_key, entry in (payload.get("Peer") or {}).items():
        if not isinstance(entry, dict):
            continue
        peers.append(_peer_from(entry, id=str(entry.get("ID") or node_key), is_self=False, paired=paired))
    peers.sort(key=lambda peer: peer.host_name.lower())

    self_entry = payload.get("Self")
    self_node = None
    if isinstance(self_entry, dict):
        self_node = _peer_from(self_entry, id=str(self_entry.get("ID") or "self"), is_self=True, paired=paired)

    current_tailnet = payload.get("CurrentTailnet")
    tailnet_name = None
    if isinstance(current_tailnet, dict):
        tailnet_name = str(current_tailnet.get("Name") or "") or None
    if tailnet_name is None:
        suffix = payload.get("MagicDNSSuffix")
        tailnet_name = str(suffix) if suffix else None

    return TailnetSnapshot(
        timestamp=timestamp or datetime.now(timezone.utc),
        backend_state=str(payload.get("BackendState") or ""),
        tailnet_name=tailnet_name,
        self_node=self_node,
        peers=tuple(peers),
        online_count=sum(1 for peer in peers if peer.is_online),
        direct_count=sum(1 for peer in peers if peer.path == PATH_DIRECT),
        derp_count=sum(1 for peer in peers if peer.path == PATH_DERP),
    )


def _peer_from(entry: Dict[str, object], id: str, is_self: bool, paired: Set[str]) -> TailnetPeer:
    ips = tuple(str(ip) for ip in (entry.get("TailscaleIPs") or []) if ip)
    cur_addr = str(entry.get("CurAddr") or "")
    relay = str(entry.get("Relay") or "")
    if "Online" in entry:
        online = bool(entry["Online"])
    else:
        # Older CLI: a live address or relay assignment implies connected.
        online = bool(cur_addr or relay)
    online = is_self or online
    if is_self:
        path = PATH_SELF
    elif not online:
        path = PATH_OFFLINE
    elif cur_addr:
        path = PATH_DIRECT
    elif relay:
        path = PATH_DERP
    else:
        path = PATH_OFFLINE
    dns_name = str(entry.get("DNSName") or "")
    return TailnetPeer(
        id=id,
        host_name=str(entry.get("HostName") or ""),
        dns_name=dns_name[:-1] if dns_name.endswith(".") else dns_name,
        os=str(entry.get("OS") or ""),
        tailscale_ips=ips,
        is_online=online,
        is_self=is_self,
        is_exit_node=bool(entry.get("ExitNode") or False),
        is_exit_node_option=bool(entry.get("ExitNodeOption") or False),
        path=path,
        relay_region=relay or None,
        latency_ms=None,  # status never carries latency; ping does
        key_expiry=_parse_rfc3339(entry.get("KeyExpiry")),
        has_argus=bool(paired) and paired.isdisjoint(ips) is False,
    )


# -- ping parsing ----------------------------------------------------------------------


def parse_ping_output(text: str) -> Tuple[str, Optional[float], Optional[str]]:
    """``tailscale ping`` output -> (path, latency_ms, relay_region).

    Handles ``pong from host (…) via 192.168.1.5:41641 in 2.4ms`` (direct)
    and ``via DERP(fra) in 18.2ms`` (DERP). The last parseable pong wins —
    a ping can upgrade DERP -> direct mid-flight; no pong line yields
    ("offline", None, None).
    """
    result: Tuple[str, Optional[float], Optional[str]] = (PATH_OFFLINE, None, None)
    for line in text.splitlines():
        derp = _DERP_PING.search(line)
        if derp:
            result = (PATH_DERP, float(derp.group(2)), derp.group(1))
            continue
        direct = _DIRECT_PING.search(line)
        if direct:
            result = (PATH_DIRECT, float(direct.group(2)), None)
    return result


# -- action helpers -----------------------------------------------------------------------


def _ssh_address(peer: TailnetPeer) -> str:
    """First IPv4 Tailscale IP (stable, routable anywhere), then any-family
    IP, then the MagicDNS name, then the host name."""
    for ip in peer.tailscale_ips:
        if ":" not in ip:
            return ip
    for ip in peer.tailscale_ips:
        return ip
    return peer.dns_name or peer.host_name


def ssh_command(peer: TailnetPeer, user: Optional[str] = None) -> str:
    """``ssh [user@]host`` for the peer (mirrors the Swift helper)."""
    address = _ssh_address(peer)
    if user:
        return f"ssh {user}@{address}"
    return f"ssh {address}"


# -- Wake-on-LAN ----------------------------------------------------------------------------


def normalize_mac(raw: str) -> Optional[str]:
    """Normalizes a ``:``- or ``-``-separated MAC to uppercase
    ``AA:BB:CC:DD:EE:FF``; None for anything else (mirrors Swift)."""
    groups = re.split(r"[:-]", raw.strip())
    if len(groups) != 6 or not all(_MAC_GROUP.match(group) for group in groups):
        return None
    return ":".join(group.upper() for group in groups)


def build_magic_packet(mac: str) -> bytes:
    """The 102-byte magic packet: 6x 0xFF then the 6-byte MAC repeated 16
    times. Raises ``ValueError`` for anything that is not a MAC."""
    normalized = normalize_mac(mac)
    if normalized is None:
        raise ValueError(f"invalid MAC address: {mac!r}")
    mac_bytes = bytes(int(group, 16) for group in normalized.split(":"))
    return b"\xff" * 6 + mac_bytes * 16


def is_wol_allowed(mac: str, allowlist: Iterable[str]) -> bool:
    """True when the MAC and an allowlist entry normalize to the same
    canonical form (the allowlist is mandatory — a Wake never fires at an
    arbitrary machine)."""
    normalized = normalize_mac(mac)
    if normalized is None:
        return False
    allowed = {normalize_mac(entry) for entry in allowlist}
    return normalized in allowed
