"""Workstation module — toolchain versions, paired-host drift, git repo
status, credential expiry, backup freshness and build timings
(Milestone 11, ADR-0007).

Pure stdlib, offline, Python 3.9+. Mirrors the Swift
``WorkstationHealthModule``
(``macos/Packages/ArgusCore/Sources/ArgusCore/Modules/WorkstationHealthModule.swift``)
and its models (``ArgusShared/Models/WorkstationModels.swift``).

Everything here is a pure parser or value type: no subprocess calls, no
privileges, no filesystem scanning, and no parser raises on malformed
input — a bad line yields ``None``/defaults, never an exception. Collection
wiring lands with the Linux collector pass, as it did for the Swift side.
"""
from __future__ import annotations

import json
import math
import os
import re
from dataclasses import dataclass, field
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional

# CertExpiryItem.kind wire values (mirror of the Swift ``Kind`` enum).
KIND_CERTIFICATE = "certificate"
KIND_PROVISIONING_PROFILE = "provisioningProfile"
KIND_MKCERT_CA = "mkcertCA"

# BackupStatus.provider wire values (mirror of the Swift ``Provider`` enum).
PROVIDER_TIME_MACHINE = "timeMachine"
PROVIDER_RESTIC = "restic"


# ---------------------------------------------------------------------------
# Value types
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class ToolchainVersion:
    name: str
    version: str
    path: Optional[str] = None

    @property
    def id(self) -> str:
        return self.name


@dataclass(frozen=True)
class ToolchainDriftItem:
    tool: str
    local_version: str
    remote_version: str
    remote_host: str

    @property
    def id(self) -> str:
        return "{}/{}".format(self.remote_host, self.tool)


@dataclass(frozen=True)
class RepoStatusSummary:
    name: str
    path: str
    branch: Optional[str]
    uncommitted_count: int
    unpushed_count: int

    @property
    def id(self) -> str:
        return self.path


@dataclass(frozen=True)
class CertExpiryItem:
    name: str
    kind: str
    expires_at: datetime
    days_remaining: int

    @property
    def id(self) -> str:
        return self.name


@dataclass(frozen=True)
class BackupStatus:
    provider: str
    last_backup_at: Optional[datetime]
    age_days: Optional[float]
    detail: str

    @property
    def id(self) -> str:
        return self.provider


@dataclass(frozen=True)
class BuildTimingRecord:
    project: str
    command: str
    duration_seconds: float
    succeeded: bool
    timestamp: datetime
    record_id: Optional[str] = None

    @property
    def id(self) -> str:
        if self.record_id is not None:
            return self.record_id
        return "{}/{}".format(self.project, self.command)


@dataclass(frozen=True)
class WorkstationSnapshot:
    timestamp: datetime
    toolchains: List[ToolchainVersion] = field(default_factory=list)
    drift: List[ToolchainDriftItem] = field(default_factory=list)
    repos: List[RepoStatusSummary] = field(default_factory=list)
    certs: List[CertExpiryItem] = field(default_factory=list)
    backups: List[BackupStatus] = field(default_factory=list)
    build_timings: List[BuildTimingRecord] = field(default_factory=list)
    status: str = "ok"
    summary: str = ""


# ---------------------------------------------------------------------------
# Parsers
# ---------------------------------------------------------------------------

_TOOL_VERSION_PATTERNS: Dict[str, "re.Pattern[str]"] = {
    "swift": re.compile(r"Apple Swift version ([0-9]\S*)"),
    "python3": re.compile(r"Python ([0-9][\w.]*)"),
    "python": re.compile(r"Python ([0-9][\w.]*)"),
    "go": re.compile(r"go version go([0-9][\w.]*)"),
    "rustc": re.compile(r"rustc ([0-9][\w.]*)"),
    "git": re.compile(r"git version ([0-9][\w.]*)"),
    "docker": re.compile(r"Docker version ([0-9][\w.]*)"),
    "brew": re.compile(r"Homebrew ([0-9][\w.]*)"),
    "node": re.compile(r"\bv([0-9][\w.]*)"),
}
_GENERIC_VERSION_PATTERN = re.compile(r"([0-9]+\.[0-9]+(?:\.[0-9]+)?)")

_OPENSSL_DATE_PATTERN = re.compile(r"([A-Z][a-z]{2} +\d{1,2} \d{2}:\d{2}:\d{2} \d{4} GMT)")
_ISO_DATE_PATTERN = re.compile(
    r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2}))"
)
_TM_STAMP_PATTERN = re.compile(r"(\d{4}-\d{2}-\d{2}-\d{6})")
_RFC3339_PATTERN = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2}))")

_MONTHS = {
    "Jan": 1, "Feb": 2, "Mar": 3, "Apr": 4, "May": 5, "Jun": 6,
    "Jul": 7, "Aug": 8, "Sep": 9, "Oct": 10, "Nov": 11, "Dec": 12,
}


def parse_toolchain_version(tool: str, output: str) -> Optional[ToolchainVersion]:
    """Version from a tool's ``--version`` output; per-tool pattern first
    (``swift --version`` prints a swift-driver version before the real one),
    generic semver fallback for unknown tools, ``None`` when nothing parses.
    """
    pattern = _TOOL_VERSION_PATTERNS.get(tool, _GENERIC_VERSION_PATTERN)
    match = pattern.search(output)
    if match is None:
        return None
    return ToolchainVersion(name=tool, version=match.group(1))


def compute_toolchain_drift(
    local: List[ToolchainVersion],
    remote_by_host: Dict[str, List[ToolchainVersion]],
) -> List[ToolchainDriftItem]:
    """Version drift between this machine and paired hosts, matched by tool
    name. Hosts are visited sorted — dictionary order is not stable and the
    item order is user-visible. Remote-only tools are skipped: absence is
    not drift.
    """
    local_by_name = {item.name: item.version for item in local}
    items: List[ToolchainDriftItem] = []
    for host in sorted(remote_by_host):
        for remote in remote_by_host[host]:
            local_version = local_by_name.get(remote.name)
            if local_version is None or local_version == remote.version:
                continue
            items.append(
                ToolchainDriftItem(
                    tool=remote.name,
                    local_version=local_version,
                    remote_version=remote.version,
                    remote_host=host,
                )
            )
    return items


def parse_git_porcelain_v2(output: str, repo_path: str) -> RepoStatusSummary:
    """``git status --porcelain=v2 --branch``: ``#`` header lines, change
    entries starting with ``1``/``2``/``u``/``?``. The ahead count
    (``# branch.ab +A -B``) is the unpushed commit count.
    """
    branch: Optional[str] = None
    unpushed = 0
    uncommitted = 0
    for line in output.splitlines():
        if line.startswith("# branch.head "):
            head = line[len("# branch.head "):].strip()
            branch = None if head == "(detached)" else head
        elif line.startswith("# branch.ab "):
            for token in line.split(" "):
                if token.startswith("+"):
                    try:
                        unpushed = int(token[1:])
                    except ValueError:
                        unpushed = 0
        elif line[:2] in ("1 ", "2 ", "u ", "? "):
            uncommitted += 1
    name = os.path.basename(os.path.normpath(repo_path))
    return RepoStatusSummary(
        name=name,
        path=repo_path,
        branch=branch,
        uncommitted_count=uncommitted,
        unpushed_count=unpushed,
    )


def parse_cert_expiry_date(raw: str) -> Optional[datetime]:
    """Expiry from either OpenSSL text
    (``notAfter=Jan 15 12:00:00 2027 GMT``, single- or double-spaced day) or
    an ISO-8601 string (fractional seconds and offsets allowed). Always
    timezone-aware UTC; ``None`` when neither shape matches.
    """
    match = _OPENSSL_DATE_PATTERN.search(raw)
    if match:
        parts = re.sub(" +", " ", match.group(1)).split(" ")
        month = _MONTHS.get(parts[0]) if parts else None
        if month is not None and len(parts) == 5:
            try:
                day = int(parts[1])
                year = int(parts[3])
                hour, minute, second = (int(p) for p in parts[2].split(":"))
                return datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc)
            except ValueError:
                pass
        return None
    match = _ISO_DATE_PATTERN.search(raw)
    if match:
        candidate = match.group(1).replace("Z", "+00:00")
        try:
            parsed = datetime.fromisoformat(candidate)
        except ValueError:
            return None
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc)
    return None


def parse_cert_expiry_lines(
    output: str,
    kind: str = KIND_CERTIFICATE,
    now: Optional[datetime] = None,
) -> List[CertExpiryItem]:
    """Lines of ``<name>\\t<raw expiry>`` (the pairing the credential
    collection step emits). Lines without a parsable date are skipped, not
    guessed. ``days_remaining`` floors toward minus infinity, so already
    expired credentials report negative days.
    """
    if now is None:
        now = datetime.now(timezone.utc)
    items: List[CertExpiryItem] = []
    for line in output.splitlines():
        if "\t" not in line:
            continue
        name, _, expiry_raw = line.partition("\t")
        name = name.strip()
        if not name:
            continue
        expires_at = parse_cert_expiry_date(expiry_raw)
        if expires_at is None:
            continue
        days_remaining = math.floor((expires_at - now).total_seconds() / 86400)
        items.append(
            CertExpiryItem(
                name=name,
                kind=kind,
                expires_at=expires_at,
                days_remaining=int(days_remaining),
            )
        )
    return items


def parse_timemachine_latest_backup(
    output: str,
    now: Optional[datetime] = None,
) -> BackupStatus:
    """``tmutil latestbackup`` output — the backup-set path or a bare stamp.
    The ``YYYY-MM-DD-HHMMSS`` token is read anywhere in the text and parsed
    as UTC so ages stay deterministic regardless of host timezone.
    """
    if now is None:
        now = datetime.now(timezone.utc)
    trimmed = output.strip()
    match = _TM_STAMP_PATTERN.search(trimmed)
    if match is None:
        return BackupStatus(
            provider=PROVIDER_TIME_MACHINE, last_backup_at=None, age_days=None, detail=trimmed
        )
    date_part, clock = match.group(1).rsplit("-", 1)
    try:
        year, month, day = (int(p) for p in date_part.split("-"))
        hour = int(clock[:2])
        minute = int(clock[2:4])
        second = int(clock[4:6])
        last_backup_at = datetime(year, month, day, hour, minute, second, tzinfo=timezone.utc)
    except ValueError:
        return BackupStatus(
            provider=PROVIDER_TIME_MACHINE, last_backup_at=None, age_days=None, detail=trimmed
        )
    age_days = math.floor((now - last_backup_at).total_seconds() / 86400)
    return BackupStatus(
        provider=PROVIDER_TIME_MACHINE,
        last_backup_at=last_backup_at,
        age_days=float(age_days),
        detail=trimmed,
    )


def parse_restic_snapshots_json(
    data: Any,
    now: Optional[datetime] = None,
) -> BackupStatus:
    """``restic snapshots --json`` — an array of snapshots with RFC 3339
    ``time``. Reports the newest snapshot; detail states the count factually.
    Accepts bytes or str.
    """
    if now is None:
        now = datetime.now(timezone.utc)
    if isinstance(data, bytes):
        text = data.decode("utf-8", errors="replace")
    elif isinstance(data, str):
        text = data
    else:
        text = str(data)
    try:
        snapshots = json.loads(text)
    except ValueError:
        return BackupStatus(
            provider=PROVIDER_RESTIC, last_backup_at=None, age_days=None,
            detail="unparsable snapshots",
        )
    if not isinstance(snapshots, list):
        return BackupStatus(
            provider=PROVIDER_RESTIC, last_backup_at=None, age_days=None,
            detail="unparsable snapshots",
        )
    times: List[datetime] = []
    for entry in snapshots:
        if isinstance(entry, dict) and isinstance(entry.get("time"), str):
            parsed = parse_rfc3339_timestamp(entry["time"])
            if parsed is not None:
                times.append(parsed)
    if not times:
        detail = "no snapshots" if not snapshots else "no parsable timestamps"
        return BackupStatus(
            provider=PROVIDER_RESTIC, last_backup_at=None, age_days=None, detail=detail
        )
    latest = max(times)
    age_days = math.floor((now - latest).total_seconds() / 86400)
    return BackupStatus(
        provider=PROVIDER_RESTIC,
        last_backup_at=latest,
        age_days=float(age_days),
        detail="{} snapshots".format(len(snapshots)),
    )


def parse_rfc3339_timestamp(raw: str) -> Optional[datetime]:
    """RFC 3339 timestamp (fraction stripped — second precision is plenty
    for backup age), normalized to UTC. Python 3.9's ``fromisoformat`` does
    not accept ``Z``, so the suffix is rewritten to ``+00:00`` first.
    """
    match = _RFC3339_PATTERN.search(raw)
    if match is None:
        return None
    candidate = match.group(1).replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(candidate)
    except ValueError:
        return None
    return parsed.astimezone(timezone.utc)


def parse_build_timing_line(line: str) -> Optional[BuildTimingRecord]:
    """One JSONL line from the opt-in build hook:
    ``{"id":"…","project":"argus","command":"npm test","durationSeconds":12.5,
    "succeeded":true,"timestamp":"2026-12-31T12:00:00Z"}``. Malformed lines
    yield ``None`` — a bad line never drops the whole file.
    """
    trimmed = line.strip()
    if not trimmed:
        return None
    try:
        payload = json.loads(trimmed)
    except ValueError:
        return None
    if not isinstance(payload, dict):
        return None
    project = payload.get("project")
    command = payload.get("command")
    duration = payload.get("durationSeconds")
    succeeded = payload.get("succeeded")
    timestamp = payload.get("timestamp")
    if not isinstance(project, str) or not isinstance(command, str):
        return None
    if not isinstance(duration, (int, float)) or isinstance(duration, bool):
        return None
    if not isinstance(succeeded, bool) or not isinstance(timestamp, str):
        return None
    parsed_time = parse_rfc3339_timestamp(timestamp)
    if parsed_time is None:
        return None
    record_id = payload.get("id")
    if not isinstance(record_id, str):
        record_id = None
    return BuildTimingRecord(
        project=project,
        command=command,
        duration_seconds=float(duration),
        succeeded=succeeded,
        timestamp=parsed_time,
        record_id=record_id,
    )
