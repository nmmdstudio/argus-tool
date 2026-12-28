"""Active-device analytics ping — `shared/specs/analytics-ping-v1.md`.

The one and only outbound analytics call: ``{"install_id", "platform"}`` and
nothing else. Mirrors the Swift ``ActiveDevicePing.sendIfDue`` ordering
exactly: opt-out wins over everything, the install ID is seeded even before
an endpoint exists, a 24h throttle applies (negative clock jumps count as
not-due), delivery retries exactly once, and the function never raises.
"""
from __future__ import annotations

import json
import time
import urllib.request
import uuid
from enum import Enum
from typing import Callable, Optional

INSTALL_ID_KEY = "install_id"
OPT_OUT_KEY = "analytics_opt_out"
LAST_PING_MS_KEY = "analytics_last_ping_ms"

THROTTLE_MS = 24 * 60 * 60 * 1000
DEFAULT_ENDPOINT = "https://ping.argus.app/v1/ping"  # TODO(infra/M4): finalize domain

#: Spec §2 — platforms as spelled in analytics-ping-v1.md.
PLATFORM_LINUX = "linux"


class PingOutcome(str, Enum):
    SKIPPED_OPT_OUT = "skipped_opt_out"
    SKIPPED_THROTTLED = "skipped_throttled"
    SKIPPED_NO_ENDPOINT = "skipped_no_endpoint"
    SENT = "sent"
    FAILED = "failed"


def new_install_id() -> str:
    """Random UUIDv4 — never hardware-, MAC-, or account-derived."""
    return str(uuid.uuid4())


def _default_send(endpoint: str, body: bytes, timeout: float = 10.0) -> int:
    request = urllib.request.Request(
        endpoint,
        data=body,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return int(response.status)


def send_if_due(
    store,
    endpoint: Optional[str] = DEFAULT_ENDPOINT,
    platform: str = PLATFORM_LINUX,
    now_ms: Optional[int] = None,
    send: Optional[Callable[[str, bytes], int]] = None,
) -> PingOutcome:
    """Deliver the heartbeat when the spec allows it right now; never raises.

    ``store`` needs only ``get_config(key) -> Optional[str]`` and
    ``set_config(key, value)`` (the storage MetricsStore provides both).
    ``send`` is the injectable transport used by tests.
    """
    try:
        # 1. Opt-out wins: no ping, not even an install ID minted.
        if store.get_config(OPT_OUT_KEY) == "true":
            return PingOutcome.SKIPPED_OPT_OUT

        # 2. Reuse the persisted install ID, or mint + persist a fresh UUIDv4.
        install_id = _valid_uuid(store.get_config(INSTALL_ID_KEY))
        if install_id is None:
            install_id = new_install_id()
            store.set_config(INSTALL_ID_KEY, install_id)

        # 3. No endpoint configured yet — the ID above is seeded for later.
        if not endpoint:
            return PingOutcome.SKIPPED_NO_ENDPOINT

        # 4. Throttle: >= 24h since the last success; a negative delta (clock
        #    jumped backwards, spec §4) counts as not-due.
        now = int(now_ms) if now_ms is not None else int(time.time() * 1000)
        last_ms = _parse_int(store.get_config(LAST_PING_MS_KEY))
        if last_ms is not None:
            if last_ms > now or now - last_ms < THROTTLE_MS:
                return PingOutcome.SKIPPED_THROTTLED

        # 5. The spec-minimal payload — nothing else may be added.
        body = json.dumps(
            {"install_id": install_id, "platform": platform}, separators=(",", ":")
        ).encode("utf-8")

        # 6. Deliver — injected transport in tests, urllib in production.
        deliver = send or _default_send

        # 7. One immediate retry, then give up until the next eligible run.
        for _ in range(2):
            try:
                status = deliver(endpoint, body)
            except Exception:
                continue
            if 200 <= status <= 299:
                store.set_config(LAST_PING_MS_KEY, str(now))
                return PingOutcome.SENT

        return PingOutcome.FAILED
    except Exception:
        return PingOutcome.FAILED


def _valid_uuid(value: Optional[str]) -> Optional[str]:
    if not value:
        return None
    try:
        return str(uuid.UUID(value))
    except ValueError:
        return None


def _parse_int(value: Optional[str]) -> Optional[int]:
    if value is None:
        return None
    try:
        return int(value)
    except ValueError:
        return None
