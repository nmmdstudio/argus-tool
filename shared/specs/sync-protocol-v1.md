# Spec: Multi-Device Sync Protocol v1 (`sync-v1`)

> **Status:** Draft — Tier 1 decisions locked for **v0.1 Prototype** (macOS Host + iOS Viewer); resolve remaining security and Tier 2/3 TODOs before expanding Host Mode.
> **Canonical references:** `ARCHITECTURE.md` §6 (Host & Viewer model, connection tiers), §7 (Security & Safety), and `shared/schema/v1.sql` (history queries).

## 1. Roles & Connection Tiers

| Tier | Transport | When | Milestone |
| --- | --- | --- | --- |
| 1 | Host TLS WebSocket; mDNS discovery or transparent mesh-VPN IP | Same LAN, or Tailscale/WireGuard/ZeroTier (no SDK required) | v0.1 Prototype ($0 infra) |
| 2 | WebRTC DataChannel; Cloudflare Worker signaling only | Away-from-home direct P2P | Phase 5 |
| 3 | Ephemeral stateless relay (Cloudflare Durable Objects, Pro) | Symmetric-NAT fallback; active only while a viewer is open | Phase 5 |

Frames (§6) are identical across all tiers — only the transport differs.

## 2. Transport (Tier 1 baseline)

- Host embeds a TLS WebSocket server: `wss://<host>:<port>/argus/v1`.
- Default port: **`48291`** (configurable override range `1024–65535`).
- Certificate strategy: per-host self-signed **RSA 2048** certificate (v0.1; ECDSA P-256 deferred due to a macOS 27.3 `SecPKCS12Import` crash on LibreSSL EC PKCS#12 bags), with its SHA-256 fingerprint pinned at pairing (§4). No CA path is required.
- Mesh VPNs (Tailscale, WireGuard, ZeroTier) work transparently at the network layer over the exact same `wss://` endpoint — **no Tailscale/VPN SDK integration** is bundled.
- [ ] TODO: verify the ~1–2 KB/s host budget with a measured `snapshot` frame.

## 3. Discovery — mDNS / Bonjour (Tier 1)

Service type: `_argus._tcp.local.`

TXT record draft:

| Key | Meaning | Draft value |
| --- | --- | --- |
| `v` | protocol version | `1` |
| `plat` | host platform | `macos` / `linux` / `windows` |
| `nm` | user-visible host name | TODO sanitization rules |
| `fp` | short TLS cert fingerprint (pairing preview) | TODO format |

- [ ] TODO: decide whether a hashed install id is exposed in TXT at all, and confirm that is acceptable under the privacy stance.
- [ ] TODO: manual-entry UX contract — `<host-or-mesh-ip>[:port]`.

## 4. Pairing (QR code / pairing code)

One-time pairing exchanges a pinned TLS certificate fingerprint plus a scoped bearer token. Compact JSON is encoded directly in the QR payload (fits easily in a small QR without extra base64url wrapping):

```json
{ "v": 1, "hosts": ["192.168.1.42", "100.88.12.5"], "port": 48291, "fp": "<sha256-hex>", "tok": "<base64url-256bit>", "perm": "ro" }
```

- `hosts` is an ordered list of candidate addresses (e.g., LAN IP and an optional auto-detected Tailscale `100.64.0.0/10` IP from local interfaces — no Tailscale SDK required). The viewer tries them in order.
- [ ] TODO: token rules — length, entropy, rotation, revocation (host UI).
- [ ] TODO: token storage — macOS/iOS Keychain, Linux Secret Service, Windows Credential Manager; never in `app_config` (see `v1.sql` note).
- [ ] TODO: re-pairing flow when the host certificate rotates.

## 5. Authentication

- Viewer sends `Authorization: Bearer <tok>` on every frame; host validates scope (`ro` vs `rw`) per request.
- [ ] TODO: constant-time comparison + rate limiting on failed auth.

## 6. Frames

Envelope: `{ "v": 1, "type": "<frame>", "ts": <epoch-millis>, ... }`

| Frame | Direction | Purpose | Draft payload |
| --- | --- | --- | --- |
| `hello` | both | handshake + capabilities | platform, argus_version, tiers supported |
| `snapshot` | host→viewer | live telemetry, ~1–2 KB/s | one `raw_samples`-shaped object |
| `history_query` | viewer→host | recent SQLite window | tier, start, end |
| `history_result` | host→viewer | rollup/raw rows | samples[] per export-v1 names |
| `ports_list` | host→viewer | listening sockets + project labels | port, proto, pid, project |
| `stop_request` | viewer→host | opt-in remote dev-server stop | port/pid (scope-checked) |
| `stop_result` | host→viewer | outcome | ok / forbidden / error + reason |
| `error` | both | protocol errors | code, message |

- [ ] TODO: `snapshot` field names must be byte-identical to `export-v1` sample keys — share one struct in code where possible.
- [ ] TODO: define the error-code table + version-negotiation failure behavior.

### 6.1 Optional modules payload (`modules` inside `snapshot` frames)

**Additive extension (ADR-0007):** hosts MAY add one `modules` object to any `snapshot` frame. Keys are module ids from `ARCHITECTURE.md` §10 (`localai`, `usage`, `containers`, `vms`, `tailnet`, `workstation`, `storage`, `digest`); values mirror the ArgusShared `ModuleSnapshot` wire keys (camelCase: `moduleID`, `timestamp`, `status`, `summary`, `metrics`, with timestamps encoded like every other date in the frame). Old viewers ignore unknown keys, so the frame stays valid v1 — no `v` bump, no negotiation.

```json
{
  "v": 1, "type": "snapshot", "ts": 1765785600000,
  "snapshot": { "…": "the existing raw_samples-shaped object" },
  "modules": {
    "localai": {
      "moduleID": "localai",
      "timestamp": "2025-12-15T12:00:00.000Z",
      "status": "ok",
      "summary": "Ollama · qwen3:14b · 81.4 tok/s",
      "metrics": {
        "decodeTokPerSec": { "number": 81.4 },
        "ttftMillis": { "number": 213 },
        "engineRunning": { "bool": true }
      }
    }
  }
}
```

Rules:

- **Metric values are typed single-key objects:** `{ "number": 42.5 }`, `{ "text": "…" }`, `{ "bool": true }`. Module payloads stay inside the snapshot budget (~1–2 KB/s): the host sends the `summary` plus the metrics viewers render — never full logs.
- **Viewers degrade gracefully.** Missing `modules` = "no module data" (older hosts); an unknown module id renders nothing; an unknown metric key is ignored. No viewer may fail on a payload it does not understand.
- **Privacy — `usage` never ships by default.** The `usage` module payload MUST NOT be included in any frame unless the user opted in via "Share usage with my devices" (AGENTS.md offline-first rule). Hosts enforce this at the seam (`ModuleRegistry.filterForSync`), before any frame is encoded.
- **Remote action safety (extends §7).** `modules` is read-only telemetry; module actions ride future additive action frames. When they land: `read` actions are allowed on `ro` and `rw`; `local-write` and `destructive` require `rw`; and `destructive` actions are **never** available remotely for `vms` and `storage`, regardless of pairing. Destructive actions confirm inline and name the target (`RemoteActionPolicy` in ArgusCore encodes this matrix).

## 7. Permissions & Safety (from `ARCHITECTURE.md` §7)

- Paired viewers are **read-only by default**.
- `stop_request` requires explicit per-host opt-in, and system/unfamiliar processes still require host-side confirmation (same rules as local kill).
- The host never exposes arbitrary command execution over sync.
- [ ] TODO: rate limits + disconnect-on-abuse rules.

## 8. Versioning

- `v: 1` appears in the envelope, TXT records, and QR payload. Additive fields only within v1; breaking changes → v2 + negotiation in `hello`.

## 9. Tier 2 & Tier 3 Wire Contracts (implemented in `infra/workers/`)

### 9.1 Tier 2 — WebRTC signaling (`infra/workers/webrtc-signaling/`)

- Route: `GET /v1/rooms/:roomId/ws?role=host|viewer` — WebSocket upgrade required (else `426`); unknown routes → `404`.
- `roomId` must match `^[a-zA-Z0-9_-]{8,64}$` (else `400`); `role` must be exactly `host` or `viewer` (else `400`).
- Room model: ephemeral, in-memory only — max **2 participants** (one `host`, one `viewer`), **5-minute idle TTL** (sliding: refreshed by each valid message). Duplicate role or third participant → HTTP `409` (or WebSocket close code `4003`).
- Message envelope: JSON **text** frames, max **16 KB** (larger → close `1009`). Allowed `type` values strictly `offer`, `answer`, `ice_candidate`, `ping` (malformed JSON or any other type → close `1003`). Valid messages are forwarded **verbatim to the other peer only**.
- Client message shape (`SignalingMessage` in `ArgusShared/Sync/SignalingClient.swift`):
  `{ "type": "offer"|"answer"|"ice_candidate"|"ping", "sdp": String?, "candidate": String?, "sdpMid": String?, "sdpMLineIndex": Int32? }`.
- The worker inspects only `type` + size and never writes SDP/ICE or telemetry to `state.storage` — the DataChannel stays end-to-end encrypted host↔viewer.

### 9.2 Tier 3 — Pro stateless relay (`infra/workers/pro-relay/`)

- Route: `GET /v1/relay/:sessionId/ws?role=host|viewer` — WebSocket upgrade required (else `426`); unknown routes → `404`.
- `sessionId` must match `^[a-zA-Z0-9_-]{8,64}$` (else `400`); `role` must be exactly `host` or `viewer` (else `400`).
- Auth: `Authorization: Bearer <token>` verified in **constant time** against `env.PRO_RELAY_TOKEN` (missing/invalid → `401`; fails closed when unconfigured). The `verifyProToken(request, env)` seam is the swap point for a Lemon Squeezy / Paddle license check.
- Relay model: one `host` + one `viewer` socket per session (duplicate role → `409` / close `4003`). Frames are **opaque** (end-to-end encrypted sync-v1 payloads), max **64 KB** (larger → close `1009`), forwarded **verbatim in both directions only while both sockets are open**; otherwise dropped silently.
- Teardown: when either peer disconnects, the other socket is closed immediately (`1000`) and all in-memory references are cleared — "active only while a viewer is open". **Zero** `state.storage` calls anywhere in the relay class.
- Client framing: sync-v1 `SyncFrame` JSON sent as WebSocket **text** messages (`ProRelayClient` in `ArgusShared/Sync/ProRelayClient.swift`; same 64 KB limit enforced client-side on send).

### 9.3 Open TODO Checklist

- [ ] Security review pass before flipping Host Mode from default-off.
- [ ] Tier 2 abuse limits (rooms/hour) without storing IPs persistently.
- [ ] Swap `verifyProToken` for a real Lemon Squeezy / Paddle license check before launching Tier 3.
