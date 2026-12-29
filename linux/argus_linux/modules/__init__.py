"""Workstation modules — Milestone 9 (ADR-0007, ARCHITECTURE.md §10).

This package is the Linux mirror of the Swift ``ArgusShared/Models/
ModuleModels.swift`` value types plus the pure-stdlib engine parsers
(``localai``) and usage accounting (``usage``). Everything here is offline:
parsers take payloads/lines in and return values out, so the whole module is
unit-testable on any host (ADR-0006 injectable-fixture discipline).

Layering: ``argus_linux.storage`` (v2) imports the value types from here;
the parsers never import storage, so the dependency stays one-directional.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime
from typing import Dict, Optional
import uuid

from argus_linux.modules.localai import (
    InstalledModel,
    ResidentModel,
    SpeedTestResult,
    classify_bottleneck,
    parse_llamacpp_metrics,
    parse_llamacpp_slots,
    parse_ollama_ps,
    parse_ollama_tags,
    parse_openai_models,
    speed_test_math,
)
from argus_linux.modules.containers import (
    ContainerPortMapping,
    ContainerSummary,
    UnixSocketHTTPClient,
    default_socket_candidates,
    parse_containers_json,
    strip_docker_log_headers,
)
from argus_linux.modules.digest import (
    BackupAgeInput,
    CertExpiryInput,
    DiskForecastInput,
    ForecastAlert,
    HardwareHealthTrend,
    MachineSpecCard,
    QuietHoursPolicy,
    WeeklyDigestReport,
    build_weekly_digest,
    compose_benchmark_delta_note,
    evaluate_notification_delivery,
    generate_forecast_alerts,
    is_within_quiet_hours,
    render_machine_spec_card_markdown,
    render_weekly_digest_markdown,
)
from argus_linux.modules.storage import (
    OutsideAllowedRootsError,
    ReclaimableCacheItem,
    SmartHealthSummary,
    StorageError,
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
from argus_linux.modules.tailnet import (
    TailnetPeer,
    TailnetSnapshot,
    build_magic_packet,
    is_wol_allowed,
    normalize_mac,
    parse_ping_output,
    parse_status_json,
    ssh_command,
)
from argus_linux.modules.usage import (
    DEFAULT_PRICING,
    ModelPricing,
    UsageRecord,
    UsageSummary,
    UsageTotals,
    parse_claude_code_jsonl,
    parse_codex_jsonl,
    resolve_pricing,
    summarize_usage,
)
from argus_linux.modules.vms import (
    VMSummary,
    parse_colima_status,
    parse_limactl_list,
    parse_multipass_list,
    parse_virsh_list,
)
from argus_linux.modules.workstation import (
    BackupStatus,
    BuildTimingRecord,
    CertExpiryItem,
    RepoStatusSummary,
    ToolchainDriftItem,
    ToolchainVersion,
    WorkstationSnapshot,
    compute_toolchain_drift,
    parse_build_timing_line,
    parse_cert_expiry_date,
    parse_cert_expiry_lines,
    parse_git_porcelain_v2,
    parse_restic_snapshots_json,
    parse_rfc3339_timestamp,
    parse_timemachine_latest_backup,
    parse_toolchain_version,
)

__all__ = [
    # -- value types (mirror Swift ModuleModels.swift) ----------------------
    "ModuleAvailability",
    "ModuleMetricValue",
    "ModuleSnapshot",
    "WorkstationEvent",
    # -- localai -------------------------------------------------------------
    "InstalledModel",
    "ResidentModel",
    "SpeedTestResult",
    "classify_bottleneck",
    "parse_llamacpp_metrics",
    "parse_llamacpp_slots",
    "parse_ollama_ps",
    "parse_ollama_tags",
    "parse_openai_models",
    "speed_test_math",
    # -- usage ----------------------------------------------------------------
    "DEFAULT_PRICING",
    "ModelPricing",
    "UsageRecord",
    "UsageSummary",
    "UsageTotals",
    "parse_claude_code_jsonl",
    "parse_codex_jsonl",
    "resolve_pricing",
    "summarize_usage",
    # -- containers ----------------------------------------------------------
    "ContainerPortMapping",
    "ContainerSummary",
    "UnixSocketHTTPClient",
    "default_socket_candidates",
    "parse_containers_json",
    "strip_docker_log_headers",
    # -- vms -----------------------------------------------------------------
    "VMSummary",
    "parse_colima_status",
    "parse_limactl_list",
    "parse_multipass_list",
    "parse_virsh_list",
    # -- tailnet -------------------------------------------------------------
    "TailnetPeer",
    "TailnetSnapshot",
    "build_magic_packet",
    "is_wol_allowed",
    "normalize_mac",
    "parse_ping_output",
    "parse_status_json",
    "ssh_command",
    # -- workstation ---------------------------------------------------------
    "BackupStatus",
    "BuildTimingRecord",
    "CertExpiryItem",
    "RepoStatusSummary",
    "ToolchainDriftItem",
    "ToolchainVersion",
    "WorkstationSnapshot",
    "compute_toolchain_drift",
    "parse_build_timing_line",
    "parse_cert_expiry_date",
    "parse_cert_expiry_lines",
    "parse_git_porcelain_v2",
    "parse_restic_snapshots_json",
    "parse_rfc3339_timestamp",
    "parse_timemachine_latest_backup",
    "parse_toolchain_version",
    # -- storage -------------------------------------------------------------
    "OutsideAllowedRootsError",
    "ReclaimableCacheItem",
    "SmartHealthSummary",
    "StorageError",
    "StorageSnapshot",
    "TargetIsAllowedRootError",
    "TargetMissingError",
    "VolumeStatus",
    "days_until_full",
    "directory_size_bytes",
    "get_volume_status",
    "move_to_xdg_trash",
    "parse_smartctl_json",
    "scan_reclaimable_caches",
    # -- digest --------------------------------------------------------------
    "BackupAgeInput",
    "CertExpiryInput",
    "DiskForecastInput",
    "ForecastAlert",
    "HardwareHealthTrend",
    "MachineSpecCard",
    "QuietHoursPolicy",
    "WeeklyDigestReport",
    "build_weekly_digest",
    "compose_benchmark_delta_note",
    "evaluate_notification_delivery",
    "generate_forecast_alerts",
    "is_within_quiet_hours",
    "render_machine_spec_card_markdown",
    "render_weekly_digest_markdown",
]


@dataclass(frozen=True)
class ModuleAvailability:
    """Whether a module can sample right now (Swift ``ModuleAvailability``).

    Exactly one of ``available`` / ``not_installed`` is True; when
    ``needs_permission`` is set it carries the human name of what is missing
    (e.g. "Full Disk Access") — the UI shows it verbatim, never a generic
    "unavailable".
    """

    available: bool = False
    not_installed: bool = False
    needs_permission: Optional[str] = None

    @classmethod
    def of_available(cls) -> "ModuleAvailability":
        return cls(available=True)

    @classmethod
    def of_not_installed(cls) -> "ModuleAvailability":
        return cls(not_installed=True)

    @classmethod
    def of_needs_permission(cls, what: str) -> "ModuleAvailability":
        return cls(needs_permission=str(what))


@dataclass(frozen=True)
class ModuleMetricValue:
    """One typed metric value (Swift ``ModuleMetricValue``): exactly one of
    number / text / boolean is set. ``kind`` is the wire discriminator
    ("number" | "text" | "bool"); ``argus_linux.storage`` maps number ->
    ``value_num`` and text/bool -> ``value_text`` ("true"/"false", v2.sql).
    """

    kind: str
    number: Optional[float] = None
    text: Optional[str] = None
    boolean: Optional[bool] = None

    @classmethod
    def of_number(cls, value: float) -> "ModuleMetricValue":
        return cls(kind="number", number=float(value))

    @classmethod
    def of_text(cls, value: str) -> "ModuleMetricValue":
        return cls(kind="text", text=str(value))

    @classmethod
    def of_bool(cls, value: bool) -> "ModuleMetricValue":
        return cls(kind="bool", boolean=bool(value))


@dataclass(frozen=True)
class ModuleSnapshot:
    """One point-in-time module reading (Swift ``ModuleSnapshot``), sampled
    every ``sample_interval``, persisted to ``module_samples`` (v2.sql), and
    shipped inside the additive sync-v1 ``modules`` payload (§6.1).
    """

    module_id: str
    timestamp: datetime
    status: str  # "ok" | "warn" | "down" — status is text first (SYSTEM.md §4)
    summary: str
    metrics: Dict[str, ModuleMetricValue] = field(default_factory=dict)


@dataclass(frozen=True)
class WorkstationEvent:
    """One user-visible module event (Swift ``WorkstationEvent``), persisted
    to ``events`` (v2.sql). The table has no UUID column: stores keep the
    rowid as identity, so ``record_event`` does not persist ``id`` and
    queries re-derive it deterministically (``uuid.UUID(int=rowid)``).
    """

    id: uuid.UUID
    timestamp: datetime
    module_id: str
    kind: str  # closed lowercase kind, e.g. "engine-restarted"
    text: str  # human sentence shown as-is
