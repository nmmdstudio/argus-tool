# Mobile Companions — iOS (v0.1 Prototype) & Android (Phase 5)

> Both apps are **viewers only**: they pair to desktop hosts and render live telemetry; they never collect local hardware metrics.

## Platforms & Code-Sharing Strategy

- **iOS (SwiftUI — v0.1 Prototype, Active):** Reuses `Codable` metric models, `sync-v1` protocol frames, QR pairing payload, and WebSocket/TLS pinning helpers directly from **`ArgusShared`** in `macos/Packages/ArgusCore/Package.swift` (zero duplication with macOS).
- **Android (Kotlin + Jetpack Compose — Phase 5, Planned):** Built after the desktop platforms (macOS, Linux, Windows) as a pure-native viewer implementing `shared/specs/sync-protocol-v1.md` and `shared/specs/analytics-ping-v1.md`.

## Contracts to Implement

- `shared/specs/sync-protocol-v1.md` — QR pairing (`hosts` array with LAN + optional Tailscale IP, port `48291`), pinned ECDSA P-256 fingerprint, frames, read-only-by-default permissions.
- `shared/specs/analytics-ping-v1.md` — `platform: "ios" | "android"` (deferred past v0.1).

## v0.1 iOS Prototype TODO Checklist (Tier 1 LAN + Tailscale)

- [x] Split `ArgusShared` target out of `macos/Packages/ArgusCore/Package.swift` (`.macOS` + `.iOS`).
- [x] Scaffold iOS SwiftUI viewer app depending on `ArgusShared`.
- [x] QR pairing scan flow (`hosts` array tried in order, pinned TLS SHA-256 fingerprint, Keychain token storage).
- [x] Bonjour discovery (`_argus._tcp.local.`) + manual `<ip-or-magicdns>[:port]` entry for Tailscale/WireGuard (no Tailscale SDK).
- [x] Live remote telemetry dashboard and listening port list per paired host.

## Later TODO Checklist (Phase 5 — Android, Tier 2/3 & Alerts)

- [ ] Scaffold Android app (Kotlin / Jetpack Compose).
- [ ] Fleet Overview list + multi-machine switcher across desktop platforms (macOS, Linux, Windows).
- [ ] Tier 2 WebRTC P2P and Tier 3 Pro stateless relay support.
- [ ] Thermal / resource-spike alerts (push + local notifications).
- [ ] Opt-in remote safe dev-server stop (read-only default per `sync-protocol-v1.md` §7).
- [ ] Active-device heartbeat with per-platform value + Settings opt-out.
- [ ] Distribution plan: TestFlight / Play internal track.

**Exit criteria:**
- **v0.1 (iOS):** Pairs to a macOS host via QR code or Bonjour and streams live telemetry & ports over LAN and Tailscale.
- **Phase 5 (Android + full mobile):** Both companions pair via QR and stream live telemetry from macOS, Linux, and Windows hosts over Tier 1/2/3 connections.
