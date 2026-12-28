# Spec: Active-Device Analytics Ping v1 (`analytics-v1`)

> **Status:** Draft — resolve TODOs before Phase 2 (macOS heartbeat integration).
> **Canonical reference:** `ARCHITECTURE.md` §8 — the payload is `{ install_id, platform }` and **nothing else**.

## 1. Purpose

Count active installs by platform. This is the **only** outbound analytics call in Argus: no usage telemetry, no crash dumps, no hardware profiles, no IP addresses.

## 2. Payload Contract

```text
POST <endpoint>/v1/ping
Content-Type: application/json

{ "install_id": "<uuid-v4>", "platform": "macos | linux | windows | ios | android" }

→ 204 No Content
```

- [ ] TODO: finalize the endpoint URL (Cloudflare Worker — see `infra/README.md`).

## 3. `install_id` Rules

- Random UUIDv4, generated once on first launch, stored locally in `app_config.install_id` (see `shared/schema/v1.sql`).
- **Never** derived from hardware IDs, MAC addresses, usernames, or advertising IDs.
- [ ] TODO: define opt-out → opt-back-in behavior (recommendation: keep the id; it exists solely for dedupe).

## 4. Throttle Rules

- Attempted once per app launch; **skipped** if the last successful ping is < 24h old.
- [ ] TODO: define the local bookkeeping key (`app_config.analytics_last_ping_ms`) and clock-jump handling (negative deltas ignored).

## 5. Server-Side Handling (Cloudflare Worker + D1/KV)

- Upserts `(install_id, platform, last_seen_date)`; dedupe on `install_id`.
- Stores nothing else: no IP addresses, no user agents, no request headers, no raw timestamps beyond the date.
- [ ] TODO: D1 upsert vs KV write — pick one; D1 recommended for the count query.
- [ ] TODO: inactive-row policy (e.g., delete rows unseen > 180 days).

## 6. Client Behavior Requirements

- Fire-and-forget: failure is silently dropped; never blocks launch, never surfaces UI errors.
- [ ] TODO: max retries (recommendation: 1 immediate retry, then give up until next eligible launch).

## 7. User Control

- Settings toggle (e.g., "Anonymous active-device ping"), stored as `app_config.analytics_opt_out`; when set, no ping is attempted at all.
- [ ] TODO: finalize Settings copy + first-run disclosure wording.

## 8. Acceptance Checklist

- [ ] Payload verified from all platforms via unit test fixtures.
- [ ] `last_seen_date` is a DATE (day granularity), not a timestamp.
- [ ] Worker code lives in `infra/` and is reviewed against §5's "nothing else" rule.
