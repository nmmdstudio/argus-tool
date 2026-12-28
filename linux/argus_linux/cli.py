"""``argus-probe`` — live telemetry, LAN/Tailscale IPs, and listening ports.

Usage::

    python3 -m argus_linux.cli                 # one report
    python3 -m argus_linux.cli --watch         # live loop every 2s
    python3 -m argus_linux.cli --watch -i 1    # 1s cadence
    python3 -m argus_linux.cli --serve         # Host Mode (sync-v1) until Ctrl+C

Runs unprivileged everywhere the module imports — on non-Linux dev hosts the
``/proc`` collectors simply report zeros/None and the report still prints.
"""
from __future__ import annotations

import argparse
import asyncio
import sys
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import List, Optional

from argus_linux.collectors import (
    CpuMemoryCollector,
    HardwareSensorCollector,
    NetworkCollector,
    collect_snapshot,
)
from argus_linux.models import SystemSnapshot
from argus_linux.ports import list_ports
from argus_linux.sync_server import HostSyncServer, classify_and_order_ipv4, detect_local_ipv4s


def _human_bytes(count: float) -> str:
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if abs(count) < 1024 or unit == "TiB":
            if unit == "B":
                return f"{int(count)} {unit}"
            return f"{count:.1f} {unit}"
        count /= 1024
    return f"{count:.1f} TiB"


def _print_report(snapshot: SystemSnapshot, hosts: List[str]) -> None:
    stamp = snapshot.timestamp.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    memory_used_gib = snapshot.memory.used_bytes / (1024 ** 3)
    memory_total_gib = snapshot.memory.total_bytes / (1024 ** 3)
    gpu = f"{snapshot.gpu.usage_percent:.1f}%" if snapshot.gpu else "n/a"
    thermal = f"{snapshot.thermal.celsius:.1f}°C" if snapshot.thermal else "n/a"
    brightness = (
        f"{snapshot.brightness.level * 100:.0f}%" if snapshot.brightness else "n/a"
    )

    print(f"── Argus probe @ {stamp} " + "─" * 20)
    print(
        f"  CPU {snapshot.cpu.usage_percent:5.1f}%   "
        f"RAM {memory_used_gib:.1f}/{memory_total_gib:.1f} GiB ({snapshot.memory.pressure})   "
        f"GPU {gpu}   Thermal {thermal}   Brightness {brightness}"
    )
    print(
        f"  Net ↓ {_human_bytes(snapshot.network.bytes_per_second_in)}/s   "
        f"↑ {_human_bytes(snapshot.network.bytes_per_second_out)}/s"
    )
    print(f"  Hosts {', '.join(hosts) if hosts else '(none detected)'}")


def _print_ports(proc_root: Path) -> None:
    try:
        entries = list_ports(proc_root)
    except OSError:
        entries = []
    print(f"── Listening ports ({len(entries)}) " + "─" * 20)
    for entry in entries:
        project = f"  [{entry.project}]" if entry.project else ""
        name = entry.process_name if entry.pid > 0 else "unowned"
        print(f"  {entry.transport:<3} :{entry.port:<5} pid {entry.pid:<7} {name}{project}")
    if not entries:
        print("  (no listening sockets found — or /proc not available on this host)")


def _serve() -> int:
    async def run() -> None:
        server = HostSyncServer()
        await server.start()
        payload = server.pairing_payload()
        print(f"Argus Host Mode listening on wss://<host>:{server.listening_port}/argus/v1")
        print(f"  fingerprint {payload.fp[:16]}…  permission {payload.perm}")
        print(f"  candidate hosts: {', '.join(payload.hosts)}")
        print("Pairing payload (QR):")
        print(f"  {payload.to_compact_json()}")
        print("Ctrl+C to stop.")
        try:
            await asyncio.Event().wait()
        except asyncio.CancelledError:
            pass
        finally:
            await server.stop()

    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass
    return 0


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        prog="argus-probe", description="Live system telemetry probe (Argus Linux)."
    )
    parser.add_argument(
        "--watch", action="store_true", help="keep printing a report every interval"
    )
    parser.add_argument(
        "-i", "--interval", type=float, default=2.0, help="watch interval seconds (default 2)"
    )
    parser.add_argument(
        "--serve", action="store_true", help="run Host Mode (sync-v1 TLS WebSocket) and exit on Ctrl+C"
    )
    parser.add_argument(
        "--proc-root", type=Path, default=Path("/proc"), help=argparse.SUPPRESS
    )
    parser.add_argument(
        "--sys-root", type=Path, default=Path("/sys"), help=argparse.SUPPRESS
    )
    args = parser.parse_args(argv)

    if args.serve:
        return _serve()

    cpu_memory = CpuMemoryCollector(proc_root=args.proc_root, sys_root=args.sys_root)
    network = NetworkCollector(proc_root=args.proc_root)
    sensors = HardwareSensorCollector(sys_root=args.sys_root)

    try:
        hosts = classify_and_order_ipv4(detect_local_ipv4s())
    except OSError:
        hosts = []

    while True:
        snapshot = collect_snapshot(cpu_memory, network, sensors)
        _print_report(snapshot, hosts)
        _print_ports(args.proc_root)
        if not args.watch:
            return 0
        try:
            time.sleep(max(args.interval, 0.2))
        except KeyboardInterrupt:
            print()
            return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
