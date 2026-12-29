"""Digest module — Linux mirror of the Swift ``DigestModule`` (Milestone 12,
Calm Retention, ADR-0007 / ARCHITECTURE.md §10).

Pure stdlib, zero cross-track coupling: the workstation/storage tracks vend
the small input values; this module composes calm forecast alerts, gates
every notification through the budget policy (quiet hours, mutes, snoozes,
opt-in digest, at most one non-critical per week), and renders the Markdown
exports. Wire strings match the Swift enum raw values byte-for-byte.
"""
from __future__ import annotations

import math
from dataclasses import dataclass, field
from datetime import datetime
from typing import Dict, List, Optional, Set

# -- delivery decisions (mirror NotificationBudgetGate.DeliveryDecision) --------

DELIVER = "deliver"
SUPPRESSED_QUIET_HOURS = "suppressedQuietHours"
SUPPRESSED_MUTED = "suppressedMuted"
SUPPRESSED_SNOOZED = "suppressedSnoozed"
SUPPRESSED_DISABLED = "suppressedDisabled"
SUPPRESSED_WEEKLY_BUDGET = "suppressedWeeklyBudget"

# -- forecast alert kinds (mirror ForecastAlert.Kind raw values) ------------------

KIND_DISK_FULL = "diskFull"
KIND_CERT_EXPIRY = "certExpiry"
KIND_BACKUP_STALE = "backupStale"


# -- value types (mirror DigestModels.swift) --------------------------------------


@dataclass(frozen=True)
class DiskForecastInput:
    volume_name: str
    mount_path: str
    days_until_full: float  # negative means already full


@dataclass(frozen=True)
class CertExpiryInput:
    name: str
    days_remaining: int  # negative means already expired


@dataclass(frozen=True)
class BackupAgeInput:
    provider_name: str
    age_days: float


@dataclass(frozen=True)
class ForecastAlert:
    """One calm forecast alert ("Disk full in ~9 days"); ``reason`` states why
    the user sees it and names the off switch (M12 rule). ``days_remaining``
    is kind-dependent: countdown for disk/cert, stale-age for backups."""

    id: str
    kind: str
    title: str
    message: str
    target: str
    days_remaining: float
    action_label: str
    reason: str


@dataclass(frozen=True)
class QuietHoursPolicy:
    """The complete notification policy (ROADMAP M12): quiet hours wrap
    midnight when ``start_hour > end_hour`` (equal hours = never quiet),
    per-kind mutes, per-alert snoozes, the opt-in weekly digest, the
    forecast-alerts off switch, and the weekly non-critical cap."""

    is_enabled: bool = True
    start_hour: int = 22
    end_hour: int = 7
    muted_kinds: Set[str] = field(default_factory=set)
    snoozed_until_by_id: Dict[str, datetime] = field(default_factory=dict)
    weekly_digest_opt_in: bool = False  # opt-in — False by default
    forecast_alerts_enabled: bool = True
    max_non_critical_per_week: int = 1


@dataclass(frozen=True)
class HardwareHealthTrend:
    battery_cycle_count: Optional[int] = None
    battery_health_percent: Optional[float] = None  # 0-100
    ssd_wear_percent: Optional[float] = None  # 0-100 consumed wear
    fan_active_hours_7d: Optional[float] = None


@dataclass(frozen=True)
class WeeklyDigestReport:
    week_start: datetime
    week_end: datetime
    build_hours: float
    total_tokens: int
    estimated_cost_usd: float
    hottest_machine: Optional[str] = None
    peak_temp_c: Optional[float] = None
    biggest_cache_growth_name: Optional[str] = None
    biggest_cache_growth_bytes: Optional[int] = None
    benchmark_delta_note: Optional[str] = None
    hardware_health: Optional[HardwareHealthTrend] = None
    events_count: int = 0
    highlights: List[str] = field(default_factory=list)


@dataclass(frozen=True)
class MachineSpecCard:
    host_name: str
    os_version: str
    cpu_summary: str
    memory_gb: float
    gpu_summary: Optional[str] = None
    engines_summary: List[str] = field(default_factory=list)
    generated_at: Optional[datetime] = None


# -- rounding / formatting parity ---------------------------------------------------


def _round_half_away(value: float) -> int:
    """Round half away from zero — the Swift ``.rounded()`` behaviour — so
    messages and percentages match the Swift module byte-for-byte."""
    return math.floor(value + 0.5) if value >= 0 else math.ceil(value - 0.5)


def _format_data_size(size_bytes: int) -> str:
    gib = size_bytes / 1_073_741_824
    if abs(gib) >= 1:
        return "%.1f GiB" % gib
    return "%.1f MiB" % (size_bytes / 1_048_576)


# -- notification budget gate ----------------------------------------------------------


def is_within_quiet_hours(at: datetime, policy: QuietHoursPolicy) -> bool:
    """True inside the quiet window: wraps midnight (22->7), same-day
    windows (13->15), equal start/end = never, disabled = never."""
    if not policy.is_enabled:
        return False
    start, end = policy.start_hour, policy.end_hour
    if start == end:
        return False
    hour = at.hour
    if start < end:
        return start <= hour < end
    return hour >= start or hour < end


def evaluate_notification_delivery(
    alert_id: str,
    kind: str,
    is_critical: bool,
    at: datetime,
    policy: QuietHoursPolicy,
    non_critical_sent_last_7_days: int,
    is_weekly_digest: bool = False,
) -> str:
    """One candidate notification against the policy. Critical alerts bypass
    quiet hours and the weekly budget (never the mutes or disabled switches).
    Order (fixed): disabled switches -> muted kind -> active snooze -> quiet
    hours -> weekly budget -> deliver."""
    if is_weekly_digest and not policy.weekly_digest_opt_in:
        return SUPPRESSED_DISABLED
    if not is_weekly_digest and not is_critical and not policy.forecast_alerts_enabled:
        return SUPPRESSED_DISABLED
    if kind in policy.muted_kinds:
        return SUPPRESSED_MUTED
    snoozed_until = policy.snoozed_until_by_id.get(alert_id)
    if snoozed_until is not None and at < snoozed_until:
        return SUPPRESSED_SNOOZED
    if not is_critical:
        if is_within_quiet_hours(at, policy):
            return SUPPRESSED_QUIET_HOURS
        if non_critical_sent_last_7_days >= max(0, policy.max_non_critical_per_week):
            return SUPPRESSED_WEEKLY_BUDGET
    return DELIVER


# -- forecast alerts ---------------------------------------------------------------

_ALERT_REASON = "Forecast alerts are on (Settings → Notifications)."


def generate_forecast_alerts(
    volumes: List[DiskForecastInput],
    certs: List[CertExpiryInput],
    backups: List[BackupAgeInput],
    disk_warning_days: float = 14,
    cert_warning_days: int = 14,
    backup_stale_days: float = 2,
) -> List[ForecastAlert]:
    """Factual, calm alerts: "Disk full in ~9 days", "Cert expires in 5
    days", "Backup 3 days old". Healthy items are ignored; every alert
    carries an action and a reason naming the off switch. Deterministic
    order: volumes, certs, backups."""
    alerts: List[ForecastAlert] = []
    for volume in volumes:
        if volume.days_until_full >= disk_warning_days:
            continue
        message = (
            "Disk full"
            if volume.days_until_full <= 0
            else "Disk full in ~%d days" % _round_half_away(volume.days_until_full)
        )
        alerts.append(
            ForecastAlert(
                id="disk:%s" % volume.mount_path,
                kind=KIND_DISK_FULL,
                title="Disk forecast",
                message=message,
                target=volume.volume_name,
                days_remaining=volume.days_until_full,
                action_label="Open Storage",
                reason=_ALERT_REASON,
            )
        )
    for cert in certs:
        if cert.days_remaining >= cert_warning_days:
            continue
        message = (
            "Cert expired" if cert.days_remaining <= 0 else "Cert expires in %d days" % cert.days_remaining
        )
        alerts.append(
            ForecastAlert(
                id="cert:%s" % cert.name,
                kind=KIND_CERT_EXPIRY,
                title="Certificate expiring",
                message=message,
                target=cert.name,
                days_remaining=float(cert.days_remaining),
                action_label="Renew",
                reason=_ALERT_REASON,
            )
        )
    for backup in backups:
        if backup.age_days <= backup_stale_days:
            continue
        alerts.append(
            ForecastAlert(
                id="backup:%s" % backup.provider_name,
                kind=KIND_BACKUP_STALE,
                title="Backup stale",
                message="Backup %d days old" % _round_half_away(backup.age_days),
                target=backup.provider_name,
                days_remaining=backup.age_days,
                action_label="Back Up Now",
                reason=_ALERT_REASON,
            )
        )
    return alerts


def compose_benchmark_delta_note(
    baseline_label: str,
    baseline_tok_per_sec: float,
    candidate_label: str,
    candidate_tok_per_sec: float,
    machine_name: str,
) -> Optional[str]:
    """One-line benchmark delta, e.g. "M4 Max decode +12% after Ollama 0.9".
    None when the baseline is unusable or the change is sub-1% noise
    (regressions render with a minus sign)."""
    if baseline_tok_per_sec <= 0:
        return None
    delta_percent = (candidate_tok_per_sec - baseline_tok_per_sec) / baseline_tok_per_sec * 100
    if abs(delta_percent) < 1:
        return None
    rounded = _round_half_away(delta_percent)
    sign = "+" if rounded >= 0 else ""
    return "%s decode %s%d%% after %s" % (machine_name, sign, rounded, candidate_label)


# -- weekly digest -------------------------------------------------------------------


def build_weekly_digest(
    week_start: datetime,
    week_end: datetime,
    build_hours: float,
    total_tokens: int,
    estimated_cost_usd: float,
    hottest_machine: Optional[str] = None,
    peak_temp_c: Optional[float] = None,
    biggest_cache_growth_name: Optional[str] = None,
    biggest_cache_growth_bytes: Optional[int] = None,
    benchmark_delta_note: Optional[str] = None,
    hardware_health: Optional[HardwareHealthTrend] = None,
    events_count: int = 0,
    extra_highlights: Optional[List[str]] = None,
) -> WeeklyDigestReport:
    """Composes the digest and derives its factual highlights (mirrors the
    Swift builder). No gamification anywhere — see the M12 Do / Never table."""
    highlights: List[str] = []
    if build_hours > 0:
        highlights.append("%.1f build hours" % build_hours)
    if total_tokens > 0:
        highlights.append("%d tokens · $%.2f estimated" % (total_tokens, estimated_cost_usd))
    if hottest_machine and peak_temp_c is not None:
        highlights.append("Hottest machine: %s (%d °C)" % (hottest_machine, _round_half_away(peak_temp_c)))
    if biggest_cache_growth_name and biggest_cache_growth_bytes is not None:
        highlights.append(
            "Biggest cache growth: %s (+%s)" % (biggest_cache_growth_name, _format_data_size(biggest_cache_growth_bytes))
        )
    if benchmark_delta_note:
        highlights.append(benchmark_delta_note)
    if hardware_health:
        if hardware_health.battery_health_percent is not None:
            highlights.append("Battery health %d %%" % _round_half_away(hardware_health.battery_health_percent))
        if hardware_health.battery_cycle_count is not None:
            highlights.append("%d battery cycles" % hardware_health.battery_cycle_count)
    if events_count > 0:
        highlights.append("%d events" % events_count)
    highlights.extend(extra_highlights or [])
    return WeeklyDigestReport(
        week_start=week_start,
        week_end=week_end,
        build_hours=build_hours,
        total_tokens=total_tokens,
        estimated_cost_usd=estimated_cost_usd,
        hottest_machine=hottest_machine,
        peak_temp_c=peak_temp_c,
        biggest_cache_growth_name=biggest_cache_growth_name,
        biggest_cache_growth_bytes=biggest_cache_growth_bytes,
        benchmark_delta_note=benchmark_delta_note,
        hardware_health=hardware_health,
        events_count=events_count,
        highlights=highlights,
    )


def _month_day(value: datetime) -> str:
    return "%s %d" % (value.strftime("%b"), value.day)  # "Dec 22" — C-locale month


def render_weekly_digest_markdown(report: WeeklyDigestReport) -> str:
    """Markdown export — plain facts, opt-in note, off switch named."""
    lines = [
        "# Weekly Digest — %s – %s" % (_month_day(report.week_start), "%s, %d" % (_month_day(report.week_end), report.week_end.year)),
        "",
        "- Build hours: %.1f" % report.build_hours,
        "- Tokens: %d ($%.2f estimated)" % (report.total_tokens, report.estimated_cost_usd),
    ]
    if report.hottest_machine and report.peak_temp_c is not None:
        lines.append("- Hottest machine: %s (%d °C)" % (report.hottest_machine, _round_half_away(report.peak_temp_c)))
    if report.biggest_cache_growth_name and report.biggest_cache_growth_bytes is not None:
        lines.append(
            "- Biggest cache growth: %s (+%s)"
            % (report.biggest_cache_growth_name, _format_data_size(report.biggest_cache_growth_bytes))
        )
    if report.benchmark_delta_note:
        lines.append("- %s" % report.benchmark_delta_note)
    health = report.hardware_health
    if health:
        if health.battery_health_percent is not None:
            lines.append("- Battery health: %d %%" % _round_half_away(health.battery_health_percent))
        if health.battery_cycle_count is not None:
            lines.append("- Battery cycles: %d" % health.battery_cycle_count)
        if health.ssd_wear_percent is not None:
            lines.append("- SSD wear: %d %%" % _round_half_away(health.ssd_wear_percent))
        if health.fan_active_hours_7d is not None:
            lines.append("- Fan active (7 d): %.1f hours" % health.fan_active_hours_7d)
    if report.events_count > 0:
        lines.append("- Events: %d" % report.events_count)
    if report.highlights:
        lines.append("")
        lines.append("## Highlights")
        for highlight in report.highlights:
            lines.append("- %s" % highlight)
    lines.append("")
    lines.append("_Opt-in weekly digest. Turn off in Settings → Notifications._")
    return "\n".join(lines)


def render_machine_spec_card_markdown(card: MachineSpecCard) -> str:
    """Markdown export of the machine spec card — paste-ready for issues and
    forums."""
    memory = "%d GB" % int(card.memory_gb) if card.memory_gb == int(card.memory_gb) else "%.1f GB" % card.memory_gb
    lines = [
        "# Machine Spec Card — %s" % card.host_name,
        "",
        "- %s" % card.os_version,
        "- %s" % card.cpu_summary,
        "- %s memory" % memory,
    ]
    if card.gpu_summary:
        lines.append("- %s" % card.gpu_summary)
    if card.engines_summary:
        lines.append("- Engines: %s" % ", ".join(card.engines_summary))
    lines.append("")
    generated = " %s" % card.generated_at.strftime("%Y-%m-%d") if card.generated_at else ""
    lines.append("_Generated%s by Argus._" % generated)
    return "\n".join(lines)
