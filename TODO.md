# Argus — Project TODO & Roadmap

> Build order: **macOS + iOS v0.1 Prototype** → **macOS Full MVP** → **Linux (Arch/Deb)** → **Windows** → **Android + Tier 2/3 & Pro Features** → **UI v2 + Developer Workstation & Local AI**. Pure-native per-platform stacks (no Rust/FFI core); `ArgusShared` shares Swift models and `sync-v1` protocol code between macOS and iOS.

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
- [x] Build full 1200×800 SwiftUI dashboard with Swift Charts historical views (Live / 1h / 24h / 7d / 30d), Fleet Overview, and macOS 26+/27 Liquid Glass chrome
- [x] Add Homebrew outdated packages checker (`brew outdated --json=v2`)
- [x] Add `ArgusHelper` XPC signature-check hardening + read-only `HelperSensorClient` seam (elevated sensor channels pending ADR-002 root need)
- [x] Add `Launch at Login` via `SMAppService.mainApp`
- [x] Integrate minimal active-device heartbeat (`install_id` + `platform: "macos"`) with Settings opt-out (Cloudflare worker implemented in `infra/`)
- [ ] Configure Developer ID signing, hardened runtime, Apple notarization, DMG packaging, and Sparkle 2 auto-updater

## Phase 3: Linux Desktop (Arch & Debian/Ubuntu)

- [x] Write Linux stack ADR (`docs/adr/0006-linux-stack.md`) and scaffold `linux/` implementing `shared/` contracts
- [x] Implement CPU, RAM, network, thermal (`hwmon`), backlight, and GPU collectors via `/proc` and `/sys`
- [x] Build port monitor + port-to-project mapping (`/proc/net/*`, `/proc/<pid>/cwd`) and UID-scoped safe kill
- [x] Add outdated package checker (`pacman` / `checkupdates` on Arch; `apt` on Debian/Ubuntu)
- [x] Build GTK4/libadwaita app skeleton, SQLite WAL store, `export-v1`, and Tier 1 Host Mode (`wss://<host>:48291/argus/v1`)
- [x] Package definitions for Arch Linux (`PKGBUILD`) and Debian/Ubuntu (`.deb` / `build-deb.sh`)
- [x] Integrate active-device heartbeat (`platform: "linux"`) with Settings opt-out

## Phase 4: Windows Desktop (C# / .NET 9 + WinUI 3)

### Core & Architecture

- [x] Accept ADR-0005 (`docs/adr/0005-windows-stack.md` — .NET 9, Windows App SDK, `Microsoft.Data.Sqlite`, Inno Setup + Velopack)
- [x] Scaffold 3 components: `Argus.App`, `Argus.Core`, `Argus.SensorService` (+ `Argus.Core.Tests`) — 148/148 static checks passed (`dotnet build`/`test` pending on Windows/CI)
- [x] Set up local IPC (Named Pipes with ACLs) between UI and Sensor Service

### Hardware & System Telemetry

- [x] Implement CPU and RAM collectors (`GetSystemTimes` / `GlobalMemoryStatusEx`)
- [x] Implement GPU and NPU sensor client seam (`ArgusSensorPipe`)
- [x] Implement hardware temperature readings seam via privileged Windows Service
- [x] Implement screen brightness tracking (WMI / Monitor Configuration API seam)
- [x] Implement live network throughput collector (`NetworkInterface` delta bytes/sec)

### Developer Toolkit

- [x] Build live and listening port monitor (`GetExtendedTcpTable` / `GetExtendedUdpTable`)
- [x] Add port-to-project mapping from process working directory (`ResolveProjectName`)
- [x] Implement safe process termination with user-scope checks and confirmation prompts
- [x] Add outdated package checker (`winget` / `scoop` parsers + async runners)

### UI, Storage, Host Mode & Distribution

- [x] Build WinUI 3 Fluent 2 `MainWindow` (1200×800 Mica `BaseAlt`), `TrayFlyoutWindow` (360×560 Acrylic), and 7 views
- [x] Connect to shared SQLite schema (`v1.sql`) and implement CSV/JSON export (`export-v1`)
- [x] Implement Tier 1 Host Mode (`wss://<host>:48291/argus/v1`)
- [x] Integrate minimal active-device heartbeat (`install_id` + `platform: "windows"`) with Settings opt-out
- [x] Add Inno Setup installer script (`windows/packaging/Argus.iss`); code signing & Velopack release pending Windows CI

## Phase 5: Android Companion, Away-From-Home P2P/Relay & Pro Features

### Android Companion (Kotlin / Jetpack Compose)

- [x] Scaffold Android companion app (Material 3 Expressive) implementing `sync-protocol-v1`
- [x] Build QR pairing, Fleet Overview, live telemetry dashboard, Keystore tokens, and opt-in safe remote port stop

### Away-From-Home Connectivity & Polish

- [x] Implement analytics ping worker (`infra/workers/analytics-ping/`), WebRTC signaling worker (Tier 2), and Pro stateless relay (Tier 3) — 36/36 `node --test` tests passed
- [ ] Deploy Cloudflare Workers (`wrangler deploy`), configure D1 & secrets, and wire production endpoint URLs
- [x] Add push/local alerts engine (`AlertEngine` in `ArgusShared`, macOS notifications wired in `AppRuntime`, Android M3E banner)
- [x] Define Free vs. Pro feature boundaries and integrate Lemon Squeezy licensing client (`LicenseManager`, 14-day offline grace, macOS Settings UI)
- [x] Add long-term trend views, benchmark comparison mode, and idle CPU/RAM profiling across all desktop platforms (`BenchmarkAnalyzer` + macOS `BenchmarksView` & Overview trend strip + `macos/Scripts/profile-idle.sh` + `linux/scripts/profile-idle.py`; Windows profiling runs on Windows host/CI)

## Phase 6: UI v2 & Developer Workstation (see ROADMAP Milestones 8–12)

### UI v2 "Instrument"
- [x] Write design system (`docs/design/SYSTEM.md`), agent taste rules (`docs/design/TASTE.md`), reference mockup (`docs/design/mockup.html`)
- [x] macOS/iOS: `ArgusTheme` token file; migrate views; keep Activity Monitor metric hues on sparklines/icons only
- [x] Linux: `style.css` tokens; Windows: `Themes/Argus.xaml`; Android: `ArgusTheme.kt`
- [x] Command palette, Calm/Dense density, new sidebar grouping
- [ ] CI: screenshot job (light/dark) per platform (Windows/Linux/Android native hosts pending) + `TASTE.md` checklist in PR template

### Modules
- [x] ADR-0007 module interface; `shared/schema/v2.sql`; sync-v1 `modules` extension spec
- [x] `localai`: Ollama, llama.cpp, LM Studio, MLX, vLLM; tok/s, TTFT, models, bottleneck line, speed test, load/unload
- [x] `usage`: Claude Code, Codex, Cursor, Gemini CLI local logs; cost table; quota windows
- [x] `containers`: Docker / OrbStack / Podman (list, stats, logs, start/stop)
- [x] `vms`: UTM, Parallels, Lima/Colima, Multipass, WSL2, Proxmox (opt-in token)
- [x] `tailnet`: peers, direct/DERP, latency, key expiry; Copy SSH, Wake-on-LAN, Screen Sharing
- [x] `workstation`: toolchain drift, unpushed repos, cert/profile expiry, backup age, build timings
- [x] `storage`: SMART/wear, reclaimable dev caches, clean-to-Trash (macOS Trash + Linux XDG Trash)
- [x] Ports: project + branch column, conflict warning, kill tree

### Calm retention
- [x] Weekly digest (opt-in), forecast alerts, quiet hours & batching, benchmark history, spec card export, events feed
- [x] Notification budget test: ≤ 1 non-critical notification/week by default
