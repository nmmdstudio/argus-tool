#!/usr/bin/env python3
"""Idle CPU/RAM profiler for the Argus Linux app.

Samples one process via /proc: CPU% from the utime+stime tick deltas in
/proc/<pid>/stat (parsed safely past a comm containing spaces/parens) and
RSS from /proc/<pid>/status (VmRSS), then evaluates the idle budgets from
ARCHITECTURE.md §1: avg CPU <= 1.5% and peak RSS <= 50 MB.

Pure stdlib, Python 3.9+. `--self-test` runs the built-in unit tests for
the /proc parsing and budget math — it works on any OS (macOS included),
no /proc required.

Exit codes: 0 = within budget, 1 = budget exceeded (or sampling failed),
            2 = usage error.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import tempfile
import time
import unittest
from typing import List, Optional, Tuple

# ---------------------------------------------------------------------------
# Pure /proc parsing + math helpers (all unit-tested via --self-test)
# ---------------------------------------------------------------------------

# /proc/<pid>/stat layout: field 1 = pid, 2 = comm, 3 = state, ..., 14 = utime,
# 15 = stime. The comm is wrapped in parentheses and may itself contain spaces
# and parentheses, so the closing paren is found with rfind(')') — the rest of
# the line (state + numbers) contains no parentheses.
_UTIME_INDEX = 11  # rest[11] == stat field 14 (utime)
_STIME_INDEX = 12  # rest[12] == stat field 15 (stime)


def parse_proc_stat(line: str) -> Tuple[int, str, List[str]]:
    """Split a /proc/<pid>/stat line into (pid, comm, rest_fields)."""
    line = line.strip()
    if not line:
        raise ValueError("empty stat line")
    open_paren = line.find("(")
    close_paren = line.rfind(")")
    if open_paren < 1 or close_paren <= open_paren:
        raise ValueError(f"malformed stat line: {line!r}")
    pid = int(line[:open_paren].strip())
    comm = line[open_paren + 1 : close_paren]
    rest = line[close_paren + 1 :].split()
    return pid, comm, rest


def cpu_ticks(line: str) -> int:
    """utime + stime (in clock ticks) from a /proc/<pid>/stat line."""
    _, _, rest = parse_proc_stat(line)
    if len(rest) <= _STIME_INDEX:
        raise ValueError(f"stat line too short for utime/stime: {rest!r}")
    return int(rest[_UTIME_INDEX]) + int(rest[_STIME_INDEX])


def parse_vm_rss_kb(status_text: str) -> int:
    """VmRSS in kB from the text of /proc/<pid>/status."""
    for line in status_text.splitlines():
        if line.startswith("VmRSS:"):
            parts = line.split()
            if len(parts) < 2:
                raise ValueError(f"malformed VmRSS line: {line!r}")
            return int(parts[1])
    raise ValueError("VmRSS not found in status text")


def cpu_percent(ticks_delta: int, ticks_per_sec: int, elapsed_sec: float) -> float:
    """CPU% from a tick delta: ticks / hz / elapsed * 100. Zero when no time passed."""
    if elapsed_sec <= 0 or ticks_per_sec <= 0:
        return 0.0
    return ticks_delta / ticks_per_sec / elapsed_sec * 100.0


def within_budget(avg_cpu: float, peak_ram_mb: float, max_cpu: float, max_ram_mb: float) -> bool:
    """Idle budget (ARCHITECTURE.md §1): avg CPU and peak RSS within limits."""
    return avg_cpu <= max_cpu and peak_ram_mb <= max_ram_mb


def comm_matches(comm: str, name: str) -> bool:
    """Exact comm match, tolerating the kernel's 15-char comm truncation."""
    if comm == name:
        return True
    return len(name) > 15 and comm == name[:15]


def find_pids_by_name(name: str, proc_root: str = "/proc") -> List[int]:
    """Scan /proc/*/comm for processes matching `name` (comm-exact)."""
    matches: List[int] = []
    try:
        entries = sorted(os.listdir(proc_root))
    except OSError:
        return matches
    for entry in entries:
        if not entry.isdigit():
            continue
        try:
            with open(os.path.join(proc_root, entry, "comm"), "r") as handle:
                comm = handle.read().strip()
        except OSError:
            continue
        if comm_matches(comm, name):
            matches.append(int(entry))
    return sorted(matches)


# ---------------------------------------------------------------------------
# Live sampling
# ---------------------------------------------------------------------------


def read_ticks(pid: int) -> int:
    with open(f"/proc/{pid}/stat", "r") as handle:
        return cpu_ticks(handle.read())


def read_rss_mb(pid: int) -> float:
    with open(f"/proc/{pid}/status", "r") as handle:
        return parse_vm_rss_kb(handle.read()) / 1024.0


def sample_process(
    pid: int, samples: int, interval: float, ticks_per_sec: int
) -> Tuple[float, float, float, float]:
    """Returns (avg_cpu_pct, max_cpu_pct, avg_ram_mb, peak_ram_mb)."""
    cpu_values: List[float] = []
    ram_values: List[float] = []
    last_ticks: Optional[int] = None
    last_time = 0.0

    for index in range(samples):
        now = time.monotonic()
        ticks = read_ticks(pid)
        ram_values.append(read_rss_mb(pid))
        if last_ticks is not None:
            cpu_values.append(
                cpu_percent(ticks - last_ticks, ticks_per_sec, now - last_time)
            )
        last_ticks = ticks
        last_time = now
        if index + 1 < samples:
            time.sleep(interval)

    if not cpu_values:
        # One sample: no delta to measure — CPU unknown, counts as 0%.
        cpu_values = [0.0]
    return (
        sum(cpu_values) / len(cpu_values),
        max(cpu_values),
        sum(ram_values) / len(ram_values),
        max(ram_values),
    )


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Idle CPU/RAM profiler for Argus (reads /proc; see ARCHITECTURE.md §1 budgets)."
    )
    parser.add_argument("--pid", type=int, help="profile this PID instead of scanning by name")
    parser.add_argument(
        "--process", default="argus", help="process name to scan /proc/*/comm for (default: argus)"
    )
    parser.add_argument("--samples", type=int, default=30, help="number of samples (default: 30)")
    parser.add_argument("--interval", type=float, default=1.0, help="seconds between samples (default: 1.0)")
    parser.add_argument("--max-cpu", type=float, default=1.5, help="budget: average CPU %% (default: 1.5)")
    parser.add_argument("--max-ram-mb", type=float, default=50.0, help="budget: peak RSS in MB (default: 50.0)")
    parser.add_argument("--json", action="store_true", help="machine-readable JSON output")
    parser.add_argument("--self-test", action="store_true", help="run built-in unit tests and exit")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)

    if args.self_test:
        unittest.main(argv=[sys.argv[0]], exit=True, verbosity=2)

    if args.samples < 1:
        print("ERROR: --samples must be at least 1", file=sys.stderr)
        return 2
    if args.interval <= 0:
        print("ERROR: --interval must be positive", file=sys.stderr)
        return 2

    pid = args.pid
    if pid is not None:
        if not os.path.isdir(f"/proc/{pid}"):
            print(f"ERROR: no process with pid {pid}", file=sys.stderr)
            return 1
    else:
        matches = find_pids_by_name(args.process)
        if not matches:
            print(f"ERROR: no running process named '{args.process}' — start the app or pass --pid", file=sys.stderr)
            return 1
        pid = matches[0]
        if len(matches) > 1:
            print(f"==> note: multiple '{args.process}' processes; profiling the lowest pid ({pid})", file=sys.stderr)

    try:
        ticks_per_sec = os.sysconf("SC_CLK_TCK")
    except (ValueError, OSError):
        ticks_per_sec = 100  # every mainstream Linux userspace ABI

    print(f"==> sampling pid {pid} ({args.process}): {args.samples} samples × {args.interval}s", file=sys.stderr)

    try:
        avg_cpu, max_cpu, avg_ram, peak_ram = sample_process(
            pid, args.samples, args.interval, ticks_per_sec
        )
    except (FileNotFoundError, ProcessLookupError):
        print(f"ERROR: process {pid} exited during sampling", file=sys.stderr)
        return 1
    except (ValueError, OSError) as error:
        print(f"ERROR: sampling failed: {error}", file=sys.stderr)
        return 1

    passed = within_budget(avg_cpu, peak_ram, args.max_cpu, args.max_ram_mb)

    result = {
        "process": args.process,
        "pid": pid,
        "samples": args.samples,
        "interval_sec": args.interval,
        "avg_cpu_pct": round(avg_cpu, 2),
        "max_cpu_pct": round(max_cpu, 2),
        "avg_ram_mb": round(avg_ram, 2),
        "peak_ram_mb": round(peak_ram, 2),
        "max_cpu_pct_budget": args.max_cpu,
        "max_ram_mb_budget": args.max_ram_mb,
        "pass": passed,
    }
    if args.json:
        print(json.dumps(result))
    else:
        print(f"==> {args.process} (pid {pid}) — {args.samples} samples × {args.interval}s")
        print(f"    CPU  avg {result['avg_cpu_pct']:.2f}% · peak {result['max_cpu_pct']:.2f}%   (budget: avg ≤ {args.max_cpu}%)")
        print(f"    RAM  avg {result['avg_ram_mb']:.2f} MB · peak {result['peak_ram_mb']:.2f} MB   (budget: peak ≤ {args.max_ram_mb} MB)")
        print("==> PASS — within idle budgets" if passed else "==> FAIL — idle budget exceeded")

    return 0 if passed else 1


# ---------------------------------------------------------------------------
# Built-in unit tests (--self-test; no /proc needed — pure helpers + a fake
# /proc tree in a temp dir)
# ---------------------------------------------------------------------------


class ParseProcStatTests(unittest.TestCase):
    def test_plain_comm(self) -> None:
        # rest[0]=state, fillers at 1..10, then utime at 11 and stime at 12.
        rest = ["S"] + [str(i) for i in range(1, 11)] + ["100", "50"]
        line = f"1234 (bash) {' '.join(rest)}"
        pid, comm, fields = parse_proc_stat(line)
        self.assertEqual(pid, 1234)
        self.assertEqual(comm, "bash")
        self.assertEqual(cpu_ticks(line), 150)

    def test_comm_with_spaces_and_parens(self) -> None:
        rest = ["S"] + [str(i) for i in range(1, 11)] + ["7", "3"]
        line = f"42 (argus (helper) v2) {' '.join(rest)}"
        pid, comm, fields = parse_proc_stat(line)
        self.assertEqual(pid, 42)
        self.assertEqual(comm, "argus (helper) v2")
        self.assertEqual(cpu_ticks(line), 10)

    def test_comm_ending_with_paren(self) -> None:
        rest = ["R", "1"] * 6 + ["9", "1"]
        line = f"7 (weird (a)b (c)) {' '.join(rest)}"
        _, comm, _ = parse_proc_stat(line)
        self.assertEqual(comm, "weird (a)b (c)")

    def test_malformed_lines_raise(self) -> None:
        with self.assertRaises(ValueError):
            parse_proc_stat("")
        with self.assertRaises(ValueError):
            parse_proc_stat("no parens at all")
        with self.assertRaises(ValueError):
            parse_proc_stat("(comm-without-pid) S 1 2 3")
        with self.assertRaises(ValueError):
            cpu_ticks("1234 (short) S 1 2")  # too short for utime/stime


class VmRssTests(unittest.TestCase):
    def test_parses_kb_value(self) -> None:
        status = "Name:\targus\nState:\tS\nVmRSS:\t  123456 kB\n"
        self.assertEqual(parse_vm_rss_kb(status), 123456)

    def test_missing_vm_rss_raises(self) -> None:
        with self.assertRaises(ValueError):
            parse_vm_rss_kb("Name:\targus\n")


class CpuPercentTests(unittest.TestCase):
    def test_delta_math(self) -> None:
        # 100 ticks at 100 Hz over 10 s = 1 CPU-second per second = 10%.
        self.assertAlmostEqual(cpu_percent(100, 100, 10.0), 10.0)

    def test_zero_elapsed_is_zero(self) -> None:
        self.assertEqual(cpu_percent(100, 100, 0.0), 0.0)


class BudgetTests(unittest.TestCase):
    def test_pass(self) -> None:
        self.assertTrue(within_budget(1.4, 49.0, 1.5, 50.0))

    def test_cpu_exceeded(self) -> None:
        self.assertFalse(within_budget(1.6, 49.0, 1.5, 50.0))

    def test_ram_exceeded(self) -> None:
        self.assertFalse(within_budget(1.4, 50.1, 1.5, 50.0))

    def test_exact_boundary_passes(self) -> None:
        self.assertTrue(within_budget(1.5, 50.0, 1.5, 50.0))


class CommMatchTests(unittest.TestCase):
    def test_exact(self) -> None:
        self.assertTrue(comm_matches("argus", "argus"))
        self.assertFalse(comm_matches("argusd", "argus"))

    def test_truncated_15_char_comm(self) -> None:
        long_name = "argus-daemon-with-long-name"
        self.assertTrue(comm_matches(long_name[:15], long_name))


class FindPidsTests(unittest.TestCase):
    def test_scans_fake_proc_tree(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            def plant(pid: str, comm: str) -> None:
                os.makedirs(os.path.join(root, pid))
                with open(os.path.join(root, pid, "comm"), "w") as handle:
                    handle.write(comm + "\n")

            plant("10", "argus")
            plant("42", "unrelated")
            plant("7", "argus")  # duplicate: lowest pid wins in the caller
            self.assertEqual(find_pids_by_name("argus", proc_root=root), [7, 10])
            self.assertEqual(find_pids_by_name("nope", proc_root=root), [])


if __name__ == "__main__":
    sys.exit(main())
