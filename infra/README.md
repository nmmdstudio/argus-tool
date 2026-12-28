# Infra — Serverless Backend (Cloudflare Workers)

> **Principles (from `ARCHITECTURE.md`):** near-zero cost, no stored telemetry, nothing
> user-identifying beyond the analytics spec. All hosted on Cloudflare (Workers, D1,
> Durable Objects). **Zero npm dependencies** — workers are plain ESM (`.mjs`) and tests
> run on Node's built-in test runner.

## Components

### 1. Analytics ping worker — `workers/analytics-ping/` (M4)

Implements `shared/specs/analytics-ping-v1.md` exactly.

- `POST /v1/ping` — validates the exact `{ install_id, platform }` payload (strict
  UUIDv4, 5 platforms, ≤ 256-byte JSON body, `Content-Type: application/json`) and
  upserts `(install_id, platform, last_seen_date)` into D1. Returns `204`.
- `GET /v1/stats` — bearer-gated (`STATS_TOKEN`, constant-time compare) aggregate
  counts: `{ total, by_platform, generated_date }`.
- `scheduled` cron (`0 3 * * *` daily) — purges rows idle > 180 days.
- **Privacy:** stores the UTC *date* only (never a timestamp); never reads, stores, or
  logs IPs (`CF-Connecting-IP`), User-Agent, or any headers. Observability is disabled
  in `wrangler.toml` so request logs can't capture headers either.

### 2. WebRTC signaling worker — `workers/webrtc-signaling/` (M8, Tier 2)

Relays SDP/ICE through short-lived rooms; never sees decrypted telemetry (the
DataChannel is E2E host↔viewer).

- `GET /v1/rooms/:roomId/ws?role=host|viewer` — validates `roomId`
  (`/^[a-zA-Z0-9_-]{8,64}$/`) and role, then upgrades into a `SignalingRoom`
  Durable Object (`idFromName(roomId)`).
- Room rules: max 2 participants (one host, one viewer), 5-minute idle TTL, duplicate
  role / third participant → `409` (HTTP) or close code `4003` (socket). Message types
  strictly `offer | answer | ice_candidate | ping`, max 16 KB, forwarded verbatim to
  the **other** peer only.
- **Privacy:** room state is ephemeral and in-memory — the room class never calls
  `state.storage` (verified by tests).

### 3. Pro stateless relay — `workers/pro-relay/` (M8, Tier 3)

Forwards encrypted packets **only while a viewer is open**; zero historical data.

- `GET /v1/relay/:sessionId/ws?role=host|viewer` — Pro-gated: bearer token verified in
  constant time against `PRO_RELAY_TOKEN` via the `verifyProToken(request, env)` seam
  (swap the body later for Lemon Squeezy / Paddle without touching the router). Missing
  or invalid token → `401` (fails closed when unconfigured).
- Relay rules: one host + one viewer socket, opaque binary/text frames forwarded only
  while **both** sockets are open, max frame 64 KB (close `1009`). On viewer disconnect
  the host socket is closed immediately and all in-memory references are cleared.
- **Stateless guarantee:** ZERO `state.storage` calls anywhere in the relay class
  (verified by tests).

## Layout

```
infra/
├── workers/
│   ├── analytics-ping/
│   │   ├── wrangler.toml          # D1 binding DB, cron "0 3 * * *", observability off
│   │   ├── migrations/0001_init.sql
│   │   └── src/index.mjs          # fetch + scheduled + exported pure helpers
│   ├── webrtc-signaling/
│   │   ├── wrangler.toml          # DO binding SIGNALING_ROOM, migration tag v1
│   │   └── src/{index.mjs, room.mjs}
│   └── pro-relay/
│       ├── wrangler.toml          # DO binding STATELESS_RELAY, migration tag v1
│       └── src/{index.mjs, relay.mjs}
└── tests/
    ├── helpers.mjs                # fake D1 / DO state / WebSocket / namespace doubles
    ├── analytics-ping.test.mjs
    ├── webrtc-signaling.test.mjs
    └── pro-relay.test.mjs
```

The worker modules import nothing Cloudflare-specific, so the same files run in
production and under plain Node. Tests inject fakes for D1, Durable Object state
(including a storage spy that proves zero storage calls), WebSockets, and namespaces.

## Tests

Requires Node.js ≥ 18 (developed on Node 26). No `npm install` needed — ever.

```bash
# from the repo root:
node --test infra/tests/*.test.mjs
```

## Bindings & secrets

| Worker | Binding / secret | Setup |
| --- | --- | --- |
| analytics-ping | D1 `DB` | `wrangler d1 create argus-analytics`, paste `database_id` into `wrangler.toml`, then `wrangler d1 migrations apply argus-analytics --remote` |
| analytics-ping | secret `STATS_TOKEN` | `wrangler secret put STATS_TOKEN` (gates `GET /v1/stats`) |
| analytics-ping | cron trigger | `0 3 * * *` already in `wrangler.toml` (daily 180-day purge) |
| webrtc-signaling | DO `SIGNALING_ROOM` | declared in `wrangler.toml`; migration tag `v1` applies on first deploy |
| pro-relay | DO `STATELESS_RELAY` | declared in `wrangler.toml`; migration tag `v1` applies on first deploy |
| pro-relay | secret `PRO_RELAY_TOKEN` | `wrangler secret put PRO_RELAY_TOKEN` (Pro license gate; fails closed when unset) |

## Deploy

Requires the Wrangler CLI (`npm i -g wrangler` or `npx wrangler`) and a logged-in
Cloudflare account (`wrangler login`). Deploy each worker from its own directory:

```bash
# 1. Analytics ping (first create the D1 database, see table above)
cd infra/workers/analytics-ping
wrangler d1 migrations apply argus-analytics --remote
wrangler secret put STATS_TOKEN
wrangler deploy

# 2. Tier 2 signaling
cd infra/workers/webrtc-signaling
wrangler deploy

# 3. Tier 3 pro relay
cd infra/workers/pro-relay
wrangler secret put PRO_RELAY_TOKEN
wrangler deploy
```

Local development: `wrangler dev` from any worker directory (D1/DO bindings are
emulated locally by Wrangler).

## Repo TODO Checklist

- [x] Scaffold `infra/workers/` layout (one worker per component; shared fixtures for payload tests).
- [ ] Secrets & deploy pipeline: CI secret names + a `wrangler deploy` job (add to `.github/workflows/ci.yml`).
- [x] Local dev via `wrangler dev` + fixture-based tests per spec (`node --test`, no wrangler needed).
- [ ] Cost review: expected $0 within free tiers at launch scale.
- [ ] Tier 2 abuse limits (rooms/hour) without storing IPs persistently.
- [ ] Swap `verifyProToken` for a real Lemon Squeezy / Paddle license check before launching Tier 3.
