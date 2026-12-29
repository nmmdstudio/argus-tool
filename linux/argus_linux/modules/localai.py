"""Local AI module — engine telemetry parsers (Milestone 9, ADR-0007).

Pure stdlib, zero network I/O: every function takes an engine HTTP payload
(dict / Prometheus text / JSONL lines) and returns values, so the whole
module is offline-testable and the collector track injects real responses
(ADR-0006 injectable-fixture discipline). Engines per ARCHITECTURE.md §10:
Ollama (``/api/ps``, ``/api/tags``, ``/api/generate``), llama.cpp
(``/metrics`` + ``/slots``), and the OpenAI-compatible ``/v1/models`` of
LM Studio / vLLM / MLX. Parsers never raise on malformed input — a bad
payload yields empty/partial results, not a crash.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Dict, Iterable, List, Optional

# -- value types ---------------------------------------------------------------


@dataclass(frozen=True)
class ResidentModel:
    """One model currently loaded in an engine."""

    name: str
    size_bytes: int = 0  # total weights size (Ollama ``size``)
    vram_bytes: int = 0  # resident-in-VRAM part (Ollama ``size_vram``)
    context_used: Optional[int] = None  # llama.cpp slot ``n_tokens``
    context_total: Optional[int] = None  # llama.cpp slot ``n_ctx``
    expires_at: Optional[str] = None  # Ollama idle-eviction ISO timestamp


@dataclass(frozen=True)
class InstalledModel:
    """One model available on the host but not necessarily loaded."""

    name: str
    parameters: str = ""  # e.g. "14.8B" (Ollama ``details.parameter_size``)
    quantization: str = ""  # e.g. "Q4_K_M" (Ollama ``details.quantization_level``)


@dataclass(frozen=True)
class SpeedTestResult:
    """Fixed-prompt speed test math from one final Ollama ``/api/generate``
    response chunk (Milestone 9: tok/s within 5 % of engine-reported values).
    """

    decode_tok_per_sec: float
    prefill_tok_per_sec: float
    ttft_ms: float


# -- Ollama --------------------------------------------------------------------


def parse_ollama_ps(payload: dict) -> List[ResidentModel]:
    """``/api/ps`` -> resident models with sizes, VRAM, and idle eviction."""
    models: List[ResidentModel] = []
    for entry in payload.get("models") or []:
        if not isinstance(entry, dict):
            continue
        name = str(entry.get("name") or entry.get("model") or "")
        if not name:
            continue
        models.append(
            ResidentModel(
                name=name,
                size_bytes=int(entry.get("size") or 0),
                vram_bytes=int(entry.get("size_vram") or 0),
                expires_at=(
                    str(entry["expires_at"]) if entry.get("expires_at") else None
                ),
            )
        )
    return models


def parse_ollama_tags(payload: dict) -> List[InstalledModel]:
    """``/api/tags`` -> installed (available) models with quant details."""
    models: List[InstalledModel] = []
    for entry in payload.get("models") or []:
        if not isinstance(entry, dict):
            continue
        name = str(entry.get("name") or "")
        if not name:
            continue
        details = entry.get("details") or {}
        models.append(
            InstalledModel(
                name=name,
                parameters=str(details.get("parameter_size") or ""),
                quantization=str(details.get("quantization_level") or ""),
            )
        )
    return models


def speed_test_math(payload: dict) -> SpeedTestResult:
    """Final ``/api/generate`` chunk -> decode/prefill tok/s + TTFT.

    Ollama durations are nanoseconds. TTFT is model load + prompt processing
    (the time before the first token can be emitted). Fully cached prompts
    (missing ``prompt_eval_*`` fields) count as zero; zero durations yield
    0.0 rates rather than dividing by zero.
    """
    load_ns = float(payload.get("load_duration") or 0)
    prompt_ns = float(payload.get("prompt_eval_duration") or 0)
    prompt_tokens = int(payload.get("prompt_eval_count") or 0)
    eval_ns = float(payload.get("eval_duration") or 0)
    eval_tokens = int(payload.get("eval_count") or 0)
    return SpeedTestResult(
        decode_tok_per_sec=eval_tokens / (eval_ns / 1e9) if eval_ns > 0 else 0.0,
        prefill_tok_per_sec=(
            prompt_tokens / (prompt_ns / 1e9) if prompt_ns > 0 else 0.0
        ),
        ttft_ms=(load_ns + prompt_ns) / 1e6,
    )


# -- llama.cpp -------------------------------------------------------------------


def parse_llamacpp_metrics(text: str) -> Dict[str, float]:
    """``/metrics`` Prometheus exposition -> {metric name: value}.

    Skips ``# HELP``/``# TYPE`` comments and blank lines; accepts the
    ``name{label="v"} value [timestamp]`` shape (labels stay part of the
    key); malformed lines are skipped, and the last sample of a repeated
    name wins (Prometheus semantics).
    """
    metrics: Dict[str, float] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        try:
            metrics[parts[0]] = float(parts[1])
        except ValueError:
            continue
    return metrics


def parse_llamacpp_slots(payload: object) -> List[ResidentModel]:
    """``/slots`` -> one ResidentModel per decoding slot.

    Accepts both the bare JSON array and the newer ``{"slots": [...]}``
    wrapper; context fill comes from ``n_tokens``/``n_ctx``.
    """
    slots: Iterable[object]
    if isinstance(payload, dict):
        slots = payload.get("slots") or []
    elif isinstance(payload, list):
        slots = payload
    else:
        return []
    models: List[ResidentModel] = []
    for entry in slots:
        if not isinstance(entry, dict):
            continue
        models.append(
            ResidentModel(
                name=str(entry.get("model") or "slot-%s" % (entry.get("id") or "?")),
                context_used=_optional_int(entry.get("n_tokens")),
                context_total=_optional_int(entry.get("n_ctx")),
            )
        )
    return models


# -- LM Studio / vLLM / MLX -------------------------------------------------------


def parse_openai_models(payload: dict) -> List[str]:
    """OpenAI-compatible ``/v1/models`` -> model ids (LM Studio, vLLM, MLX)."""
    models: List[str] = []
    for entry in payload.get("data") or []:
        if isinstance(entry, dict) and entry.get("id"):
            models.append(str(entry["id"]))
    return models


# -- bottleneck line --------------------------------------------------------------


def classify_bottleneck(
    models: List[ResidentModel],
    thermal_c: Optional[float] = None,
    memory_pressure: Optional[float] = None,
) -> str:
    """One-word bottleneck for the Local AI header (ROADMAP M9).

    Precedence, loudest first: ``thermal`` (>= 85 °C is throttling territory)
    -> ``paging`` (>= 90 % system memory pressure starves the engine) ->
    ``VRAM spill`` (some weights outside VRAM) -> ``CPU offload`` (no VRAM
    residency at all). Empty string when everything is healthy — a healthy
    machine stays quiet (SYSTEM.md signal budget).
    """
    if thermal_c is not None and float(thermal_c) >= 85.0:
        return "thermal"
    if memory_pressure is not None and float(memory_pressure) >= 90.0:
        return "paging"
    for model in models:
        if model.size_bytes > 0 and 0 < model.vram_bytes < model.size_bytes:
            return "VRAM spill"
    for model in models:
        if model.size_bytes > 0 and model.vram_bytes == 0:
            return "CPU offload"
    return ""


def _optional_int(value: object) -> Optional[int]:
    if value is None:
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None
