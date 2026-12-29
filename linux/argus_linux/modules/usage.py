"""Usage module — local coding-agent token & cost accounting (Milestone 9).

Offline-only (ADR-0007 privacy rule): parses the local CLI logs
(``~/.claude/projects/**/*.jsonl``, ``~/.codex/sessions``) and prices them
against the shipped, user-editable table. Nothing here touches the network,
and nothing here exports anywhere — sharing is gated behind the user's
"Share usage with my devices" opt-in elsewhere.
"""
from __future__ import annotations

import json
from dataclasses import dataclass
from typing import Dict, Iterable, List, Optional, Tuple

# -- pricing ---------------------------------------------------------------------


@dataclass(frozen=True)
class ModelPricing:
    """USD per one million tokens (input / output)."""

    input_per_mtok: float
    output_per_mtok: float


# Shipped defaults (user-editable): keys are longest-match prefixes without
# date suffixes, so "claude-sonnet-4-5-20250929" prices at "claude-sonnet-4".
DEFAULT_PRICING: Dict[str, ModelPricing] = {
    "claude-opus-4": ModelPricing(input_per_mtok=15.0, output_per_mtok=75.0),
    "claude-sonnet-4": ModelPricing(input_per_mtok=3.0, output_per_mtok=15.0),
    "claude-3-5-sonnet": ModelPricing(input_per_mtok=3.0, output_per_mtok=15.0),
    "claude-3-5-haiku": ModelPricing(input_per_mtok=0.8, output_per_mtok=4.0),
    "gpt-5": ModelPricing(input_per_mtok=1.25, output_per_mtok=10.0),
    "gemini-2.5-pro": ModelPricing(input_per_mtok=1.25, output_per_mtok=10.0),
}


def resolve_pricing(
    model: str, table: Optional[Dict[str, ModelPricing]] = None
) -> Optional[ModelPricing]:
    """Longest-prefix match for a model id; None when unknown.

    Unknown models price at zero (never guess): the summary shows their
    tokens but no invented dollars.
    """
    if table is None:
        table = DEFAULT_PRICING
    best_key: Optional[str] = None
    for key in table:
        if model.startswith(key) and (best_key is None or len(key) > len(best_key)):
            best_key = key
    return table.get(best_key) if best_key is not None else None


# -- records ---------------------------------------------------------------------


@dataclass(frozen=True)
class UsageRecord:
    """One deduplicated API message from a coding-agent CLI log.

    ``day`` is the UTC calendar date ("YYYY-MM-DD") taken from the entry
    timestamp; ``project`` is injected by the caller from the log path/cwd;
    ``message_id`` + ``request_id`` are the streaming-dedupe keys (kept for
    auditing, not needed once deduplicated).
    """

    day: str
    project: str
    model: str
    input_tokens: int
    output_tokens: int
    message_id: str = ""
    request_id: str = ""


def _keep_max(
    best: Dict[Tuple[str, str], UsageRecord], key: Tuple[str, str], record: UsageRecord
) -> None:
    current = best.get(key)
    if (
        current is None
        or record.input_tokens + record.output_tokens
        > current.input_tokens + current.output_tokens
    ):
        best[key] = record


# -- Claude Code -----------------------------------------------------------------


def parse_claude_code_jsonl(
    lines: Iterable[str], project: str = ""
) -> List[UsageRecord]:
    """Claude Code session JSONL -> deduplicated usage records.

    Claude Code streams assistant messages across several JSONL lines with
    growing usage totals, so records sharing one (``requestId``,
    ``message.id``) pair are the same API message: keep the line with the max
    token totals (ccusage-style dedupe). Entries without either id cannot
    be correlated and are kept as-is. Torn/malformed lines are skipped.
    """
    best: Dict[Tuple[str, str], UsageRecord] = {}
    unkeyed: List[UsageRecord] = []
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(entry, dict):
            continue
        message = entry.get("message") or {}
        usage = message.get("usage") or {}
        if not isinstance(message, dict) or not isinstance(usage, dict):
            continue
        input_tokens = int(usage.get("input_tokens") or 0)
        output_tokens = int(usage.get("output_tokens") or 0)
        if input_tokens == 0 and output_tokens == 0:
            continue  # user turns / tool results / meta lines carry no usage
        record = UsageRecord(
            day=str(entry.get("timestamp") or "")[:10],
            project=project,
            model=str(message.get("model") or ""),
            input_tokens=input_tokens,
            output_tokens=output_tokens,
            message_id=str(message.get("id") or ""),
            request_id=str(entry.get("requestId") or ""),
        )
        if record.message_id or record.request_id:
            _keep_max(best, (record.request_id, record.message_id), record)
        else:
            unkeyed.append(record)
    return list(best.values()) + unkeyed


# -- Codex CLI ---------------------------------------------------------------------


def parse_codex_jsonl(
    lines: Iterable[str], project: str = "", default_model: str = ""
) -> List[UsageRecord]:
    """Codex CLI session rollout JSONL -> deduplicated usage records.

    Codex appends one ``response.completed`` event per API turn with an
    OpenAI-shaped ``usage`` object; replays can repeat a ``response.id``,
    so records dedupe on it keeping the max token totals (same rule as the
    Claude parser). The model comes from the line when present, else
    ``default_model`` (the rollout's turn context is threaded by the
    caller). Torn/malformed lines are skipped.
    """
    best: Dict[Tuple[str, str], UsageRecord] = {}
    unkeyed: List[UsageRecord] = []
    for line in lines:
        line = line.strip()
        if not line:
            continue
        try:
            entry = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(entry, dict):
            continue
        response = entry.get("response") or {}
        usage = response.get("usage") if isinstance(response, dict) else None
        if not isinstance(usage, dict):
            continue
        input_tokens = int(usage.get("input_tokens") or 0)
        output_tokens = int(usage.get("output_tokens") or 0)
        if input_tokens == 0 and output_tokens == 0:
            continue
        record = UsageRecord(
            day=str(entry.get("timestamp") or "")[:10],
            project=project,
            model=str(entry.get("model") or default_model or ""),
            input_tokens=input_tokens,
            output_tokens=output_tokens,
            message_id=str(response.get("id") or ""),
        )
        if record.message_id:
            _keep_max(best, (record.message_id, ""), record)
        else:
            unkeyed.append(record)
    return list(best.values()) + unkeyed


# -- summary ------------------------------------------------------------------------


@dataclass(frozen=True)
class UsageTotals:
    input_tokens: int
    output_tokens: int
    total_tokens: int
    cost_usd: float


@dataclass(frozen=True)
class UsageSummary:
    """Tokens and estimated cost overall, per UTC day, and per project."""

    totals: UsageTotals
    per_day: Dict[str, UsageTotals]
    per_project: Dict[str, UsageTotals]


def _cost_usd(record: UsageRecord, table: Dict[str, ModelPricing]) -> float:
    pricing = resolve_pricing(record.model, table)
    if pricing is None:
        return 0.0
    return (
        record.input_tokens / 1_000_000 * pricing.input_per_mtok
        + record.output_tokens / 1_000_000 * pricing.output_per_mtok
    )


def _add(bucket: Dict[str, UsageTotals], key: str, record: UsageRecord, cost: float) -> None:
    current = bucket.get(key)
    if current is None:
        bucket[key] = UsageTotals(
            input_tokens=record.input_tokens,
            output_tokens=record.output_tokens,
            total_tokens=record.input_tokens + record.output_tokens,
            cost_usd=cost,
        )
    else:
        bucket[key] = UsageTotals(
            input_tokens=current.input_tokens + record.input_tokens,
            output_tokens=current.output_tokens + record.output_tokens,
            total_tokens=current.total_tokens
            + record.input_tokens
            + record.output_tokens,
            cost_usd=current.cost_usd + cost,
        )


def summarize_usage(
    records: List[UsageRecord], table: Optional[Dict[str, ModelPricing]] = None
) -> UsageSummary:
    """Aggregate deduplicated records into totals, per-day, per-project, and
    estimated cost USD (unknown models cost 0.0 — never a guess)."""
    if table is None:
        table = DEFAULT_PRICING
    per_day: Dict[str, UsageTotals] = {}
    per_project: Dict[str, UsageTotals] = {}
    all_input = 0
    all_output = 0
    all_cost = 0.0
    for record in records:
        cost = _cost_usd(record, table)
        _add(per_day, record.day, record, cost)
        _add(per_project, record.project, record, cost)
        all_input += record.input_tokens
        all_output += record.output_tokens
        all_cost += cost
    return UsageSummary(
        totals=UsageTotals(
            input_tokens=all_input,
            output_tokens=all_output,
            total_tokens=all_input + all_output,
            cost_usd=all_cost,
        ),
        per_day=per_day,
        per_project=per_project,
    )
