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

## 7. Permissions & Safety (from `ARCHITECTURE.md` §7)

- Paired viewers are **read-only by default**.
- `stop_request` requires explicit per-host opt-in, and system/unfamiliar processes still require host-side confirmation (same rules as local kill).
- The host never exposes arbitrary command execution over sync.
- [ ] TODO: rate limits + disconnect-on-abuse rules.

## 8. Versioning

- `v: 1` appears in the envelope, TXT records, and QR payload. Additive fields only within v1; breaking changes → v2 + negotiation in `hello`.

## 9. Open TODO Checklist

- [ ] Tier 2 signaling message contract (WebRTC SDP/ICE relay via Worker — see `infra/README.md`).
- [ ] Tier 3 relay packet format + "active only while viewer is open" semantics.
- [ ] Security review pass before flipping Host Mode from default-off.
