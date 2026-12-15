# Infra — Serverless Backend (Phase 3–4)

> **Status:** Not started. Placeholder with deployment checklists.
> **Principles (from `ARCHITECTURE.md`):** near-zero cost, no stored telemetry, nothing user-identifying beyond the analytics spec. All hosted on Cloudflare (Workers, D1/KV, Durable Objects).

## Components

### 1. Analytics ping worker — M4

Implements `shared/specs/analytics-ping-v1.md` exactly.

- [ ] TODO: scaffold worker + `wrangler.toml`; pick domain.
- [ ] TODO: D1 upsert `(install_id, platform, last_seen_date)`; verify no IP/UA/header is logged anywhere (incl. Cloudflare analytics settings).
- [ ] TODO: count query for internal use; inactive-row purge job.

### 2. WebRTC signaling worker — M8 (Tier 2)

Cloudflare Worker relaying SDP/ICE offers/answers through short-lived rooms; never sees decrypted telemetry (DataChannel is E2E host↔viewer).

- [ ] TODO: room model (pairing-code room IDs, TTL, max participants = 2).
- [ ] TODO: message schema for offer/answer/candidate frames.
- [ ] TODO: abuse limits (rooms/hour per IP) without storing IPs persistently.

### 3. Pro stateless relay — M8 (Tier 3)

Cloudflare Durable Object forwarding encrypted packets **only while a viewer is open**; zero historical data stored anywhere.

- [ ] TODO: DO lifecycle (spin up on connect, evict on viewer disconnect).
- [ ] TODO: confirm nothing is persisted (no durable storage writes).
- [ ] TODO: cost model + Pro-gating rule (license check before relay alloc).

## Repo TODO Checklist

- [ ] Scaffold `infra/workers/` layout (one worker per component; shared fixtures for payload tests).
- [ ] Secrets & deploy pipeline: CI secret names + a `wrangler deploy` job (add to `.github/workflows/ci.yml`).
- [ ] Local dev via `wrangler dev` + fixture-based tests per spec.
- [ ] Cost review: expected $0 within free tiers at launch scale.
