# Mobile Companions — Phase 4 (Milestone 8)

> **Status:** Not started. Placeholder with the M8 checklist.
> Both apps are **viewers only**: they pair to desktop hosts and render live telemetry; they never collect local hardware metrics.

## Platforms

- **iOS:** SwiftUI — reuse models/protocol types from `macos/Packages/ArgusCore` where practical.
- **Android:** Kotlin + Jetpack Compose.

## Contracts to Implement

- `shared/specs/sync-protocol-v1.md` — QR pairing, frames, read-only-by-default permissions.
- `shared/specs/analytics-ping-v1.md` — `platform: "ios" | "android"`.

## M8 TODO Checklist

- [ ] Scaffold iOS app (SwiftUI); decide the shared-code strategy with `ArgusCore`.
- [ ] Scaffold Android app (Kotlin / Jetpack Compose).
- [ ] QR pairing scan flow (sync-protocol §4) with pinned TLS fingerprint.
- [ ] Fleet Overview list + multi-machine switcher.
- [ ] Live remote telemetry dashboard per paired host.
- [ ] Thermal / resource-spike alerts (push + local notifications).
- [ ] Opt-in remote port inspection + safe dev-server stop (read-only default per sync-protocol §7).
- [ ] Active-device heartbeat with per-platform value + Settings opt-out.
- [ ] Distribution plan: TestFlight / Play internal track.

**Exit criteria (ROADMAP M8):** both companions pair via QR and stream live host telemetry over Tier 1/2/3 connections.
