# Argus — Build Roadmap & Setup Guide

This document turns the high-level architecture ([`ARCHITECTURE.md`](./ARCHITECTURE.md)) and task checklist ([`TODO.md`](./TODO.md)) into an execution-ready build roadmap, concrete repository setup, and milestone plan.

---

## 1. Recommended Repository & Toolchain Setup

### 1.1 Repo Hygiene (Do First)
- **Add a root `.gitignore`** covering macOS (`.DS_Store`), Xcode (`DerivedData/`, `*.xcuserstate`, `*.xcodeproj` if generated), SwiftPM (`.build/`, `.swiftpm/`), .NET/Windows (`bin/`, `obj/`, `.vs/`), Mobile (`build/`, `.gradle/`), and local secrets/signing certs (`*.p12`, `*.cer`, `.env`).
- **Untrack `.DS_Store`** currently committed in git (`git rm --cached .DS_Store`).
- **Adopt Conventional Commits & branch protection** on `main` once CI is wired up.

### 1.2 Monorepo Layout
Align with [`README.md`](./README.md) and separate cross-platform contracts from native platform code:

```text
argus-tool/
├── shared/
│   ├── schema/
│   │   └── v1.sql                   # Canonical SQLite WAL schema (raw + rollups + migrations)
│   └── specs/
│       ├── export-v1.md             # Canonical CSV columns & JSON export schema
│       ├── sync-protocol-v1.md      # Host/Viewer TLS WS frames, QR payload, mDNS TXT records
│       └── analytics-ping-v1.md     # { install_id, platform } contract & 24h throttle rules
├── macos/
│   ├── project.yml                  # XcodeGen project spec (reproducible .xcodeproj, no pbxproj conflicts)
│   ├── Packages/
│   │   └── ArgusCore/               # Swift Package with ArgusShared (macOS+iOS) and ArgusCore (macOS) targets
│   ├── ArgusApp/                    # SwiftUI dashboard + AppKit NSStatusItem menu-bar UI + Host Mode
│   ├── ArgusHelper/                 # Minimal SMAppService privileged XPC daemon (sensors only, Phase 2)
│   └── Scripts/                     # Signing, notarization, DMG/Sparkle appcast scripts
├── linux/                           # Phase 3: native Linux app, tray agent, sensor collector (Arch & Deb)
├── windows/                         # Phase 4: .NET 9 + WinUI 3 app, tray agent, Windows Sensor Service
├── mobile/                          # iOS (v0.1 prototype, SwiftUI) & Android (Phase 5, Kotlin/Compose) companions
├── infra/                           # Phase 2 (ping worker) & Phase 5 (WebRTC signaling, Pro relay)
├── docs/
│   └── adr/                         # Architecture Decision Records
├── .github/workflows/               # CI: Swift build/test/lint, later Windows & release pipelines
├── ARCHITECTURE.md
├── ROADMAP.md
├── TODO.md
└── README.md
```

### 1.3 Local Development Setup (macOS — Primary Target)
Verified against this workstation (Apple Silicon `arm64`, Xcode + Swift 6, Homebrew `xcodegen` & `swiftlint` installed):

1. **Project generation:** Use **XcodeGen** (`macos/project.yml`) so multi-target Xcode configuration (App, Helper, Tests, entitlements, signing) stays declarative and merge-safe.
2. **Core Swift Package (`ArgusCore`):**
   - Swift 6 language mode with strict concurrency checking enabled from day 1.
   - Split into **`ArgusShared`** (`.macOS` + `.iOS`: snapshot models, `sync-v1` frames, QR payload, TLS pinning/WebSocket helpers) and **`ArgusCore`** (`.macOS` only: collectors, `PortMonitor`, SQLite store, exporters, Host Mode server).
   - **SQLite (Phase 2):** [`GRDB.swift`](https://github.com/groue/GRDB.swift) (mature WAL mode, typed migrations, `ValueObservation`, Swift 6 support).
   - **Testing:** Swift Testing (`import Testing`) for fast `swift test` runs without booting the full app.
   - **Linting/Formatting:** `swiftlint` (already installed) + optional `swift-format` (bundled with Swift 6 toolchain).
3. **Auto-updates (Phase 2):** [`Sparkle 2`](https://sparkle-project.org/) with EdDSA-signed appcasts hosted on GitHub Releases or Cloudflare R2.
4. **Linux Toolchain (Phase 3):** Pure-native implementation targeting Arch Linux (`.pkg.tar.zst`) and Debian/Ubuntu (`.deb`), using `/proc`, `/sys`, `pacman`, and `apt`. Stack ADR to be written before Phase 3 kickoff.
5. **Windows Toolchain (Phase 4):** Recommend **C# / .NET 9 + WinUI 3 (Windows App SDK)** + `Microsoft.Data.Sqlite` + MSIX/Inno Setup + Velopack. Pure-native per-platform stacks avoid introducing a Rust/FFI boundary across desktop platforms.

---

## 2. Key Architecture Decisions to Lock In Early (ADRs)

Resolve these in `docs/adr/` during **M0** before writing UI code—each prevents costly rewrites later:

| ADR | Decision | Recommendation |
| :--- | :--- | :--- |
| **ADR-001** | **macOS Process Topology** | Combine the **Menu-Bar Agent (`NSStatusItem`)** and **Main Dashboard Window** into a **single `Argus.app` binary** (toggle `NSApp.activationPolicy` between `.accessory` when dashboard is closed and `.regular` when open). Keep only the privileged sensor daemon as a separate `SMAppService` process. This halves idle RAM, eliminates an extra IPC hop, and avoids dual SQLite writers. |
| **ADR-002** | **Apple Silicon Sensors vs. Privileged Helper** | Run a hardware spike in M1 first. On Apple Silicon, `IOReport` (GPU/ANE/power) and `IOHIDEventSystem` (temperatures) can often be read **without root**, while Intel SMC or restricted counters require root. Design a `SensorProvider` protocol so Argus works immediately in user space and only prompts for `SMAppService` elevation where the OS requires it. |
| **ADR-003** | **SQLite Concurrency & Downsampling** | Single writer actor in `ArgusCore` using SQLite **WAL mode** (`busy_timeout = 5000`, `synchronous = NORMAL`). Batch inserts (e.g., flush every 5–10s from an in-memory ring buffer) to keep SSD writes and idle CPU minimal. Run scheduled rollups (1s → 1m → 15m) and pruning on a low-priority background timer. |
| **ADR-004** | **Port-to-Project Resolution** | Use `libproc` (`proc_pidinfo` / `proc_pidfdinfo`) for sockets + `PROC_PIDVNODEPATHINFO` for CWD, walking up to the nearest `.git` / `package.json` / `Cargo.toml` / `Package.swift` / `pyproject.toml` to label dev servers cleanly without spawning `lsof` every second. |
| **ADR-005** | **Windows Stack** | Commit to **C# / .NET + WinUI 3** implementing the exact contracts in `shared/` (SQLite schema, CSV/JSON export, sync protocol). |

---

## 3. Build Roadmap (Vertical-Slice Milestones)

Each milestone ends in a **runnable, verifiable artifact** rather than unintegrated layers. Phases map directly to [`TODO.md`](./TODO.md).

### Phase 0 — Foundations & Contracts

#### Milestone 0: Repo Bootstrap & Shared Specifications
- **Scope:**
  - Add `.gitignore`, untrack `.DS_Store`, create monorepo folders (`shared/`, `macos/`, `docs/adr/`, `.github/workflows/`).
  - Finalize bundle IDs (e.g., `com.<domain>.argus`, helper `com.<domain>.argus.helper`) and license.
  - Write `shared/schema/v1.sql` (raw samples table, 1-min and 15-min rollup tables, `app_config`, indexes).
  - Write `shared/specs/export-v1.md`, `shared/specs/analytics-ping-v1.md`, and `shared/specs/sync-protocol-v1.md`.
  - Write ADR-001 through ADR-004.
  - Set up GitHub Actions CI workflow skeleton for `swift test` and `swiftlint`.
- **Exit Criteria:** Clean git tree with `.gitignore`, all `shared/` specs reviewed, and CI green on an empty `ArgusCore` package.

---

### Phase 1 — v0.1 Prototype (macOS + iOS Companion, Tier 1 LAN/Tailscale)

Goal: ship a working solo prototype quickly with **pure-native Swift**, sharing `ArgusShared` between macOS and iOS and using transparent network-layer Tailscale (no SDK).

#### Milestone 1: `ArgusShared`, User-Space Collectors & Dev Toolkit
- **Scope:**
  - Split `macos/Packages/ArgusCore/Package.swift` into **`ArgusShared`** (`.macOS` + `.iOS`: `SystemSnapshot` models, `sync-v1` frames, QR pairing payload, TLS pinning helpers) and **`ArgusCore`** (`.macOS` only).
  - Implement user-space macOS collectors (no privileged helper in v0.1):
    - CPU & RAM (`host_statistics64`, `sysctl`)
    - Network throughput (`getifaddrs` delta bytes/sec)
    - Screen brightness (`CoreDisplay` / `IOKit` fallback)
    - Best-effort Apple Silicon GPU/NPU/thermal spike (`IOReport` / `IOHIDEventSystem`), documenting privilege findings in ADR-002.
  - Implement native `libproc` TCP/UDP listening socket scanner + port-to-project resolver (PID → executable path + CWD → git root / manifest name) + UID-scoped safe `SIGTERM` termination.
- **Exit Criteria:** `argus-probe` prints live 1s user-space metrics and listening dev-server ports; `ArgusCore` & `ArgusShared` unit tests pass.

#### Milestone 2: macOS Menu-Bar UI, Host Mode & iOS Viewer Prototype
- **Scope:**
  - Build `Argus.app` (`NSStatusItem` live compact icons, `360×560` SwiftUI popover with sparklines & port stop controls, basic dashboard window).
  - Add macOS **Host Mode** (`NWListener` TLS WebSocket on `wss://<host>:48291/argus/v1` with self-signed ECDSA P-256 cert, Bonjour `_argus._tcp.local.` advertisement, and QR code with ordered `hosts` list containing LAN IP + optional auto-detected Tailscale `100.64.0.0/10` IP).
  - Build iOS SwiftUI companion viewer depending on **`ArgusShared`**: QR scan / Bonjour discovery / manual Tailscale IP entry, pinned TLS fingerprint, live telemetry & listening ports view.
- **Exit Criteria:** iPhone pairs with Mac over QR/Bonjour and streams live metrics & ports over both LAN and Tailscale (no Tailscale SDK).

---

### Phase 2 — macOS Full MVP & Release

#### Milestone 3: Persistence, Rollups, Historical Dashboard & Privileged Helper
- **Scope:**
  - Add GRDB.swift SQLite WAL store from `shared/schema/v1.sql` (buffered batch writer, 24h raw retention, 1m/15m rollups, CSV/JSON exporters passing `export-v1` fixtures).
  - Upgrade the `1200×800` SwiftUI Dashboard window with Swift Charts historical views (1h / 24h / 7d / 30d), hardware breakdown, searchable port-to-project table, Homebrew outdated checker (`brew outdated --json=v2`), CSV/JSON export UI, and Settings.
  - Implement `ArgusHelper` (`SMAppService.daemon` + XPC with read-only allowlist & code-signing requirement check) for any sensors confirmed to need elevation in ADR-002; graceful fallback when helper is not installed.
  - Add `Launch at Login` via `SMAppService.mainApp`.
  - Integrate minimal active-device heartbeat (`{ install_id, platform: "macos" }`, 24h throttle, Settings opt-out) + lightweight Cloudflare Worker + D1/KV counter.
  - Configure Developer ID signing, Hardened Runtime, Apple Notarization (`notarytool`), DMG packaging, and Sparkle 2 auto-updates.
- **Exit Criteria:** Signed, notarized macOS build installs cleanly on a fresh Mac, passes Gatekeeper, exports valid CSV/JSON, auto-updates via Sparkle test feed, and meets idle resource budgets (< 1.5% CPU, < 50 MB RAM).

---

### Phase 3 — Linux Desktop (Arch & Debian/Ubuntu)

#### Milestone 4: Native Linux App, Tray Agent & Packaging
- **Scope:**
  - Add Linux stack ADR in `docs/adr/` and scaffold `linux/` implementing `shared/` contracts (`v1.sql`, `export-v1`, `sync-protocol-v1`, `analytics-ping-v1` with `platform: "linux"`).
  - Implement native collectors via `/proc` and `/sys` (CPU, RAM, network, `hwmon` thermals, backlight brightness, GPU where exposed).
  - Implement port monitor & port-to-project mapping (`/proc/net/tcp*`, `/proc/net/udp*`, `/proc/<pid>/cwd`) + UID-scoped safe kill.
  - Add outdated package checker (`pacman`/`checkupdates` on Arch; `apt` on Debian/Ubuntu).
  - Build system-tray agent, dashboard window, Host Mode (`wss://<host>:48291/argus/v1`), and native packaging (`.pkg.tar.zst` / PKGBUILD and `.deb`).
- **Exit Criteria:** Linux builds read/export the exact same SQLite/CSV/JSON schemas and stream Tier 1 telemetry to the macOS/iOS/Linux viewers.

---

### Phase 4 — Windows Desktop (C# / .NET 9 + WinUI 3)

#### Milestone 5: Windows Desktop App, Tray Agent & Sensor Service
- **Scope:**
  - Accept ADR-0005 and scaffold `windows/` solution (.NET 9 + WinUI 3):
    - `Argus.Core` (shared SQLite WAL schema, rollups, CSV/JSON export, collectors interface)
    - `Argus.App` (1200×800 WinUI 3 Dashboard + System Tray icon & flyout)
    - `Argus.SensorService` (Windows Service communicating over ACL-restricted Named Pipes)
  - Implement telemetry collectors: PDH + `GlobalMemoryStatusEx` (CPU/RAM), DXGI/PDH GPU & NPU counters, IP Helper `GetIfTable2` (Network), WMI + DDC/CI `GetMonitorBrightness` (Brightness), privileged service thermals.
  - Implement developer toolkit: `GetExtendedTcpTable` / `GetExtendedUdpTable`, process path/CWD project mapping, UID/session-scoped safe kill, `winget upgrade` / `scoop status` checker.
  - Integrate Host Mode (`wss://<host>:48291/argus/v1`), active-device heartbeat (with opt-out), code signing, MSIX/Inno Setup installer, and auto-updater.
- **Exit Criteria:** Windows build reads/exports the exact same SQLite/CSV/JSON schemas as macOS/Linux, achieves feature parity, and passes signing + install verification on Windows 10/11.

---

### Phase 5 — Android Companion, Away-From-Home P2P/Relay & Pro Features

#### Milestone 6: Android Companion (Kotlin / Jetpack Compose)
- **Scope:**
  - Scaffold Android viewer app in `mobile/` implementing `sync-protocol-v1` and `analytics-ping-v1` (`platform: "android"`).
  - QR pairing (`hosts` array with LAN + optional Tailscale IP, pinned TLS fingerprint), Bonjour/mDNS discovery, live multi-host Fleet Overview, and opt-in safe remote port stop.
- **Exit Criteria:** Android companion pairs via QR and streams live telemetry from macOS, Linux, and Windows hosts over Tier 1 connections.

#### Milestone 7: Tier 2/3 Connectivity, Alerts & Monetization
- **Scope:**
  - **Tier 2 (P2P):** Deploy Cloudflare Worker WebRTC signaling service for STUN/ICE DataChannel hole-punching (E2E encrypted device-to-device).
  - **Tier 3 (Pro Relay):** Deploy Cloudflare Durable Objects ephemeral stateless relay for strict symmetric NATs (active only while viewer is open; zero stored telemetry).
  - Finalize Free vs. Pro boundaries (e.g., Free = local monitoring, dev toolkit, CSV/JSON export, LAN/VPN Fleet View; Pro = extended analytics/benchmarks, custom alert rules, stateless relay fallback).
  - Integrate Lemon Squeezy or Paddle license key validation with offline grace period.
  - Implement customizable alert thresholds (sustained high temp, RAM/CPU pressure, port conflicts) with native notifications across desktop & mobile, benchmark comparison views, and idle footprint profiling.
- **Exit Criteria:** Direct P2P and Pro relay failover work across cellular/restricted Wi-Fi, licensing/offline caching is verified, and alert overhead meets budgets.

---

### Phase 6 — Developer Workstation & Local AI (all desktop platforms, viewers read-only first)

Principle: **useful every day, never sticky.** Argus earns its place by answering questions
developers already have, then getting out of the way.

#### Milestone 8: UI v3 Native-First (prerequisite)
- **Status:** Code migration complete across **all 5 platforms** — **macOS** (`ArgusTheme.swift`, grouped sidebar, status line, `⌘K` palette, Calm/Dense density, inline stop confirm, Light/Dark screenshots), **iOS** (`ArgusTheme.swift`, 4-tab bar, inline stop confirm, Light/Dark screenshots), **Linux** (`style.css` theme file + `export-v1` null-omission parity), **Windows** (`Themes/Argus.xaml`, zero raw `FontSize`/off-scale spacing/`Consolas`, grouped nav, `Ctrl+K`, `Needs attention`, Calm/Dense, inline stop confirm — 153/153 static checks), and **Android** (single `ArgusTheme.kt`, hairline neutral tags, `StatusSquare`, zero off-scale `dp`, inline stop/remove confirm, 4-tab bar — Gradle green). `.gitignore` fixed so `windows/src/Argus.App/` is tracked. Phase 6 foundations landed: `ADR-0007`, `shared/schema/v2.sql`, `sync-protocol-v1.md` §6.1, `ModuleModels.swift`, and `WorkstationModule.swift`.
- **Remaining QA:** Native screenshot capture on a Windows host (WinUI), Linux host (GTK4/libadwaita), and working Android emulator/device (emulator crashed during startup on this Mac).
- Implement `docs/design/SYSTEM.md` v3 tokens as one theme file per platform; migrate views; keep Activity Monitor metric hues on sparklines/icons only.
- Add command palette (`⌘K` / `Ctrl K`), Calm/Dense density setting, new sidebar grouping (Machine · AI · Fleet · Me).
- **Exit:** every platform passes the `TASTE.md` checklist with light/dark screenshots in CI artifacts.

#### Milestone 9: Local AI Station & Usage
- **Status:** Complete on **macOS** (`LocalAIModule`, `UsageModule`, `MetricsStore` SQLite v2, `LocalAIView`, `UsageView`, live `tok/s` on Overview & Popover, Light/Dark screenshots) and **Linux** (`storage.py` SQLite v2, `modules/localai.py`, `modules/usage.py`, 99/99 unit tests). Windows UI panels pending native host.
- `localai` module: engines (Ollama, llama.cpp, LM Studio, MLX, vLLM), decode/prefill tok/s, TTFT, resident models + memory, context fill, prompt-cache hits, tokens per joule (where power is available), bottleneck line (paging / VRAM spill / thermal / CPU offload).
- Fixed-prompt speed test with saved history per model × machine; load/unload; restart engine.
- `usage` module: coding-agent tokens/cost by day & project, quota-window countdown, local-vs-cloud split and estimated savings.
- **Exit:** tok/s within 5 % of engine-reported values; usage totals match `ccusage`-style parsers on fixtures.

#### Milestone 10: Containers, VMs & Tailnet
- **Status:** Complete on **macOS** (`ContainersModule`, `VMsModule`, `TailnetModule`, `ContainersVMsView`, `TailnetView`, inline Stop confirm, Light/Dark screenshots, 40-peer parse `< 100 ms`) and **Linux** (`modules/{containers,vms,tailnet}.py`, 131/131 unit tests). Windows UI panels pending native host.
- `containers`, `vms`, `tailnet` modules (see `ARCHITECTURE.md` §10); Fleet shows Tailscale peers even without Argus installed (as "basic" devices: online, path, latency).
- Actions: Copy SSH, Wake-on-LAN (allowlist), open Screen Sharing/RDP; container start/stop/logs.
- **Exit:** works with Docker Desktop, OrbStack and Podman; tailnet of 40 peers renders in < 100 ms.

#### Milestone 11: Workstation Health & Storage
- **Status:** Complete on **macOS** (`WorkstationHealthModule`, `StorageModule`, `WorkstationView`, `StorageView`, inline Move-to-Trash confirm, Ports `gitBranch` + `Conflict` tag + `terminateProcessTree`, Light/Dark screenshots) and **Linux** (`modules/workstation.py`, `modules/storage.py` with freedesktop.org XDG Trash, 190/190 unit tests across repo). Windows UI panels pending native host.
- Toolchain drift across paired machines, repos with unpushed/uncommitted work, dev cert & provisioning-profile expiry, backup age, build timings (opt-in shell hook), reclaimable caches with clean-to-Trash.
- Port view gains project + git branch, port-conflict warning, kill process tree.
- **Exit:** no new privileges required on macOS; idle overhead stays within Phase 2 budget (+≤0.3 % CPU).

#### Milestone 12: Calm Retention
- **Status:** Complete on **macOS** (`DigestModule`, `NotificationBudgetGate`, `WeeklyDigestView`, opt-in weekly digest default-off, quiet hours wrap-around, snooze/mute, forecast alerts in Overview `Needs attention`, Machine Spec Card Markdown export, changelog events feed, Light/Dark screenshots) and **Linux** (`modules/digest.py`, ≤ 1 non-critical notification/week budget test green on both Swift and Python).
Features that bring users back because they help, with explicit anti-patterns banned:

| Do | Never |
|--|--|
| Opt-in **weekly digest** (Monday, one notification or none): build hours, tokens used, hottest machine, biggest cache growth | Streaks, XP, badges, leaderboards |
| **Forecast alerts**: "disk full in ~9 days", "cert expires in 5 days", "backup 3 days old" | Re-engagement pushes ("We miss you") |
| **Quiet hours**, alert batching, per-alert snooze, "mute this kind" | Red badge counts on the app icon for non-urgent things |
| **Benchmark history**: "M4 Max decode +12 % after Ollama 0.9" | Infinite feeds, autoplay, gamified dashboards |
| **Hardware health trends**: battery cycles, SSD wear, fan hours | Dark-pattern upsells inside alerts |
| **Machine spec card** export (Markdown/PNG) for issues and forums | Default-on sharing |
| **Changelog of your machine**: events feed (device offline, update installed) | Notifications without an action |

- **Exit:** every notification type has an off switch and a stated reason; default install sends ≤ 1 non-critical notification per week.

### Later / Ideas backlog (validated against community tools, not committed)
- Prometheus `/metrics` export and Home Assistant sensor integration.
- Uptime checks for localhost/tailnet URLs; TLS expiry of self-hosted services.
- GitHub Actions / CI run status for current repos; local test-run timings.
- Per-process power/energy impact; "what woke my fans" log.
- `argus` CLI (`argus status --json`, `argus ports`, `argus ai bench`) for scripting and SSH sessions.
- Raspberry Pi / headless Linux "host only" build.

## 4. Suggested Immediate Next Actions

1. **Milestone 8 first:** land the `SYSTEM.md` theme file on macOS + iOS, then Linux, Windows, Android. Use `docs/design/mockup.html` as visual reference.
2. **Write ADR-0007** "Module interface & sync `modules` extension" and `shared/schema/v2.sql`.
3. **Ship `localai` + `tailnet`** (highest community demand), then `usage`, `containers`, `vms`.
4. **Deploy Cloudflare Workers** (still open from Phase 5) and finalize brand/bundle IDs (Phase 0).
5. **Keep `TODO.md` synced** as the checkbox tracker; this file holds order and exit criteria.
