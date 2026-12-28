# Argus — Project TODO & Roadmap

> Build order: **macOS + iOS v0.1 Prototype** → **macOS Full MVP** → **Linux (Arch/Deb)** → **Windows** → **Android + Tier 2/3 & Pro Features**. Pure-native per-platform stacks (no Rust/FFI core); `ArgusShared` shares Swift models and `sync-v1` protocol code between macOS and iOS.

## Phase 0: Project Setup & Shared Foundations

- [ ] Finalize brand name, domain, and bundle/package identifiers
- [x] Initialize monorepo structure (`macos/`, `windows/`, `mobile/`, `shared/`, `docs/`; add `linux/` in Phase 3)
- [x] Define shared SQLite schema for historical metrics (`shared/schema/v1.sql`)
- [x] Define standard CSV and JSON export schemas (`shared/specs/export-v1.md`)
- [x] Design minimal active-device ping spec (`shared/specs/analytics-ping-v1.md` — `install_id` UUIDv4 + `platform` incl. `linux`)
- [x] Draft Tier 1 multi-device sync protocol spec (`shared/specs/sync-protocol-v1.md` — port `48291`, ECDSA P-256 pinning, QR `hosts` array, SDK-free Tailscale)
- [ ] Finalize Figma designs (menu-bar/tray icons, 360×560 popover, 1200×800 main dashboard, Fleet Overview)

## Phase 1: v0.1 Prototype — macOS + iOS Companion (Tier 1 LAN & Tailscale)

### Shared Swift Layer (`ArgusShared` — macOS + iOS)

- [x] Split `ArgusShared` target out of `macos/Packages/ArgusCore/Package.swift` (`.macOS` + `.iOS`)
- [x] Share `Codable` `SystemSnapshot` models, `sync-v1` frames, QR `hosts` payload, and WebSocket/TLS pinning helpers

### macOS User-Space Telemetry & Dev Toolkit

- [x] Implement CPU and RAM utilization collectors (`host_statistics64`, `sysctl`)
- [x] Implement live network upload/download speed collector (`getifaddrs`)
- [x] Implement screen brightness tracking (`CoreDisplay` / `IOKit`)
- [x] Implement best-effort user-space Apple Silicon GPU/NPU/thermal readings (`IOReport` / `IOHIDEventSystem`; thermal verified unprivileged in ADR-002)
- [x] Build live and listening TCP/UDP port scanner (`libproc`) + port-to-project mapping (CWD → git root / manifest)
- [x] Implement safe process termination (user-owned `SIGTERM` only; confirmation prompt for system processes)

### macOS UI & Tier 1 Host Mode

- [x] Build AppKit menu-bar status items (`NSStatusItem`) with live stat icons
- [x] Build 360×560 SwiftUI popover for quick metrics and port stop controls
- [x] Build basic dashboard window with live telemetry and pairing QR code
- [x] Embed TLS WebSocket Host Mode server (`NWListener`, `wss://<host>:48291/argus/v1`, self-signed RSA 2048 cert; ECDSA P-256 deferred due to macOS 27.3 `SecPKCS12Import` bug)
- [x] Advertise via Bonjour (`_argus._tcp.local.`) and generate QR with ordered `hosts` list (LAN IP + optional auto-detected Tailscale `100.64.0.0/10` IP — no Tailscale SDK)

### iOS Companion Viewer (SwiftUI)

- [x] Scaffold iOS SwiftUI viewer app depending on `ArgusShared`
- [x] Implement QR pairing scan flow (`hosts` tried in order, pinned TLS SHA-256 fingerprint, Keychain token)
- [x] Add Bonjour discovery + manual `<ip-or-magicdns>[:port]` entry for Tailscale/WireGuard
- [x] Build live remote telemetry dashboard and listening port list per paired host

## Phase 2: macOS Full MVP & Release

- [x] Add persistent SQLite3 WAL store (`MetricsStore`), 24h raw retention, 1m/15m rollups, and CSV/JSON export (`export-v1`)
- [x] Build full 1200×800 SwiftUI dashboard with Swift Charts historical views (Live / 1h / 24h / 7d / 30d) and macOS 26+/27 Liquid Glass chrome
- [x] Add Homebrew outdated packages checker (`brew outdated --json=v2`)
- [ ] Scaffold `ArgusHelper` (`SMAppService.daemon` + XPC) only for sensors confirmed to require elevation in ADR-002
- [x] Add `Launch at Login` via `SMAppService.mainApp`
- [x] Integrate minimal active-device heartbeat (`install_id` + `platform: "macos"`) with Settings opt-out (endpoint pending worker deploy)
- [ ] Configure Developer ID signing, hardened runtime, Apple notarization, DMG packaging, and Sparkle 2 auto-updater

## Phase 3: Linux Desktop (Arch & Debian/Ubuntu)

- [ ] Write Linux stack ADR and scaffold `linux/` implementing `shared/` contracts
- [ ] Implement CPU, RAM, network, thermal (`hwmon`), backlight, and GPU collectors via `/proc` and `/sys`
- [ ] Build port monitor + port-to-project mapping (`/proc/net/*`, `/proc/<pid>/cwd`) and UID-scoped safe kill
- [ ] Add outdated package checker (`pacman` / `checkupdates` on Arch; `apt` on Debian/Ubuntu)
- [ ] Build system-tray agent, dashboard window, and Tier 1 Host Mode (`wss://<host>:48291/argus/v1`)
- [ ] Package for Arch Linux (`.pkg.tar.zst` / PKGBUILD) and Debian/Ubuntu (`.deb`)
- [ ] Integrate active-device heartbeat (`platform: "linux"`) with Settings opt-out

## Phase 4: Windows Desktop (C# / .NET 9 + WinUI 3)

### Core & Architecture

- [ ] Accept ADR-0005 (pin .NET 9, Windows App SDK, MSIX vs. Inno Setup)
- [ ] Scaffold 3 components: Main Dashboard App, System Tray Agent, Windows Sensor Service
- [ ] Set up local IPC (Named Pipes with ACLs) between UI and Sensor Service

### Hardware & System Telemetry

- [ ] Implement CPU and RAM collectors (PDH / Win32 APIs)
- [ ] Implement GPU and NPU collectors (DXGI / PDH GPU Engine / DirectML or NPU counters)
- [ ] Implement hardware temperature readings via privileged Windows Service
- [ ] Implement screen brightness tracking (WMI / Monitor Configuration API)
- [ ] Implement live network throughput collector (IP Helper API)

### Developer Toolkit

- [ ] Build live and listening port monitor (`GetExtendedTcpTable` / `GetExtendedUdpTable`)
- [ ] Add port-to-project mapping from process executable path and working directory
- [ ] Implement safe process termination with user-scope checks and confirmation prompts
- [ ] Add outdated package checker (`winget` / `scoop` CLI integration)

### UI, Storage, Host Mode & Distribution

- [ ] Build system-tray agent with live stat icons and flyout popover
- [ ] Build main dashboard window matching macOS feature parity
- [ ] Connect to shared SQLite schema and implement CSV/JSON export
- [ ] Implement Tier 1 Host Mode (`wss://<host>:48291/argus/v1`)
- [ ] Integrate minimal active-device heartbeat (`install_id` + `platform: "windows"`) with Settings opt-out
- [ ] Set up code signing and installer packaging (MSIX / Inno Setup) + auto-updater

## Phase 5: Android Companion, Away-From-Home P2P/Relay & Pro Features

### Android Companion (Kotlin / Jetpack Compose)

- [ ] Scaffold Android companion app implementing `sync-protocol-v1` and `analytics-ping-v1` (`platform: "android"`)
- [ ] Build QR pairing, Fleet Overview, live multi-host telemetry dashboard, and opt-in safe remote port stop

### Away-From-Home Connectivity & Polish

- [ ] Implement serverless WebRTC signaling worker (Cloudflare Worker) for direct P2P hole-punching (Tier 2)
- [ ] Implement optional Pro on-demand stateless relay fallback for strict NAT/firewall networks (Tier 3)
- [ ] Add push/local alerts for thermal or resource spikes across desktop & mobile
- [ ] Define Free vs. Pro feature boundaries and integrate licensing (Lemon Squeezy / Paddle)
- [ ] Add long-term trend views, benchmark comparison mode, and idle CPU/RAM profiling across all desktop platforms
