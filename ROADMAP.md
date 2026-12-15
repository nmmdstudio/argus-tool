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
│   │   └── ArgusCore/               # Swift Package: models, Collector protocol, GRDB/SQLite, exporters
│   ├── ArgusApp/                    # SwiftUI dashboard + AppKit NSStatusItem menu-bar UI
│   ├── ArgusHelper/                 # Minimal SMAppService privileged XPC daemon (sensors only)
│   └── Scripts/                     # Signing, notarization, DMG/Sparkle appcast scripts
├── windows/                         # Phase 2: .NET + WinUI 3 app, tray agent, Windows Sensor Service
├── mobile/                          # Phase 4: iOS (SwiftUI) & Android (Kotlin/Compose) companions
├── infra/                           # Phase 3–4: minimal ping worker, WebRTC signaling, Pro relay (Cloudflare)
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
   - **SQLite:** [`GRDB.swift`](https://github.com/groue/GRDB.swift) (mature WAL mode, typed migrations, `ValueObservation`, Swift 6 support).
   - **Testing:** Swift Testing (`import Testing`) for fast `swift test` runs without booting the full app.
   - **Linting/Formatting:** `swiftlint` (already installed) + optional `swift-format` (bundled with Swift 6 toolchain).
3. **Auto-updates (M4):** [`Sparkle 2`](https://sparkle-project.org/) with EdDSA-signed appcasts hosted on GitHub Releases or Cloudflare R2.
4. **Windows Toolchain (Phase 2):** Recommend **C# / .NET 9 + WinUI 3 (Windows App SDK)** + `Microsoft.Data.Sqlite` + MSIX/Inno Setup + Velopack. Because macOS is committed to Swift, native C#/WinUI 3 gives first-class Win32/PDH/DXGI/Named Pipes interop without introducing a Rust FFI boundary.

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

### Phase 1 — macOS MVP (Primary Launch Target)

#### Milestone 1: `ArgusCore` Engine & Telemetry Spike
- **Scope:**
  - Scaffold `macos/Packages/ArgusCore` (Swift 6, GRDB.swift, Swift Testing).
  - Define canonical metric types (`SystemSnapshot`, `CpuMetrics`, `MemoryMetrics`, `GpuMetrics`, `NpuMetrics`, `ThermalReading`, `NetworkThroughput`, `DisplayBrightness`) and the `Collector` protocol + `CollectorBus` scheduler.
  - Implement user-space collectors:
    - CPU & RAM (`host_statistics64`, `sysctl`)
    - Network throughput (`getifaddrs` delta bytes/sec)
    - Screen brightness (`CoreDisplay` / `IOKit` fallback)
  - Run Apple Silicon GPU/NPU/thermal spike (`IOReport` / `IOHIDEventSystem` / SMC) and document exact privilege requirements in ADR-002.
  - Implement SQLite WAL store from `shared/schema/v1.sql`, buffered batch writer, 24h raw retention, 1m/15m rollup aggregator, and CSV/JSON exporters.
- **Exit Criteria:** A small CLI test harness (`argus-probe`) prints live 1s metrics, persists to SQLite, runs rollups, exports valid CSV/JSON, and all `ArgusCore` unit tests pass.

#### Milestone 2: macOS Menu-Bar App & Quick-Glance Popover
- **Scope:**
  - Create `macos/project.yml` (XcodeGen) and generate the macOS app target (`Argus.app`).
  - Implement AppKit `NSStatusItem` manager with live-rendered compact icons (CPU, RAM, Net, Temp) and notch/menu-bar hiding resilience.
  - Build the `360×560` SwiftUI popover showing real-time sparklines, top telemetry cards, and Settings shortcut.
  - Implement `Launch at Login` via `SMAppService.mainApp`.
- **Exit Criteria:** `Argus.app` runs in the menu bar with smooth 1–2s updates, < 1.5% idle CPU and < 50 MB RAM measured in Instruments.

#### Milestone 3: Developer Toolkit (Ports, Safe Process Control & Homebrew)
- **Scope:**
  - Build native `libproc` TCP/UDP listening socket scanner (no polling `lsof` subprocess).
  - Implement port-to-project resolver (PID → executable path + CWD → git root / manifest name).
  - Implement safe process termination:
    - Hard-block non-current-UID processes (never escalate to kill).
    - Detect system/critical/unfamiliar processes and require explicit confirmation dialog.
    - Graceful `SIGTERM` with optional `SIGKILL` fallback after timeout.
  - Add background Homebrew outdated checker (`brew outdated --json=v2`, cached & user-triggered refresh).
  - Wire port list + stop controls into the `360×560` popover.
- **Exit Criteria:** Local dev servers (Node, Python, Docker, Swift, etc.) appear within 2s with project names and stop cleanly from the popover; unit tests verify UID/system-process safety guards.

#### Milestone 4: Main Dashboard, Privileged Helper & macOS Release Pipeline
- **Scope:**
  - Build the `1200×800` SwiftUI Dashboard window (Swift Charts historical views: 1h / 24h / 7d / 30d, hardware breakdown, searchable port-to-project table, Homebrew updates tab, CSV/JSON export UI, Settings).
  - Implement `ArgusHelper` (`SMAppService.daemon` + XPC with read-only allowlist & code-signing requirement check) for any sensors confirmed to need elevation in M1; ensure graceful fallback when helper is not installed.
  - Integrate minimal active-device heartbeat (`{ install_id, platform }`, 24h throttle, Settings opt-out) + deploy lightweight Cloudflare Worker + D1/KV counter.
  - Configure Developer ID signing, Hardened Runtime, Apple Notarization (`notarytool`), DMG packaging, and Sparkle 2 auto-updates.
- **Exit Criteria:** Signed, notarized macOS build installs cleanly on a fresh Mac, passes Gatekeeper, auto-updates via Sparkle test feed, and meets idle resource budgets.

---

### Phase 2 — Windows MVP (Feature Parity)

#### Milestone 5: Windows Desktop App, Tray Agent & Sensor Service
- **Scope:**
  - Scaffold `windows/` solution (.NET + WinUI 3):
    - `Argus.Core` (shared SQLite WAL schema, rollups, CSV/JSON export, collectors interface)
    - `Argus.App` (1200×800 WinUI 3 Dashboard + System Tray icon & flyout)
    - `Argus.SensorService` (Windows Service communicating over ACL-restricted Named Pipes)
  - Implement telemetry collectors: PDH + `GlobalMemoryStatusEx` (CPU/RAM), DXGI/PDH GPU & NPU counters, IP Helper `GetIfTable2` (Network), WMI + DDC/CI `GetMonitorBrightness` (Brightness), privileged service thermals.
  - Implement developer toolkit: `GetExtendedTcpTable` / `GetExtendedUdpTable`, process path/CWD project mapping, UID/session-scoped safe kill, `winget upgrade` / `scoop status` checker.
  - Integrate active-device heartbeat (with opt-out), code signing, MSIX/Inno Setup installer, and auto-updater.
- **Exit Criteria:** Windows build reads/exports the exact same SQLite/CSV/JSON schemas as macOS, achieves feature parity, and passes signing + install verification on Windows 10/11.

---

### Phase 3 — Polish, Alerts & Monetization

#### Milestone 6: Pro Tier, Alerts & Performance Hardening
- **Scope:**
  - Finalize Free vs. Pro boundaries (e.g., Free = local monitoring, dev toolkit, CSV/JSON export, LAN/VPN Fleet View; Pro = extended analytics/benchmarks, custom alert rules, stateless relay fallback).
  - Integrate Lemon Squeezy or Paddle license key validation with offline grace period.
  - Implement customizable alert thresholds (sustained high temp, RAM/CPU pressure, port conflicts) with native notifications.
  - Add benchmark comparison & long-term trend views.
  - Profile and optimize idle CPU/RAM and battery impact on both macOS and Windows.
- **Exit Criteria:** Verified end-to-end license activation/offline caching, low-overhead alert engine, and documented idle performance benchmarks.

---

### Phase 4 — Multi-Device Fleet View & Mobile Companions

#### Milestone 7: Tier 1 Multi-Device Monitoring (LAN & Mesh VPN)
- **Scope:**
  - Implement **Host Mode** on macOS and Windows: embedded TLS HTTPS/WebSocket server streaming ~1–2 KB/s JSON snapshots + recent SQLite history queries.
  - Implement mDNS/Bonjour discovery (`_argus._tcp.local`) and manual Tailscale/WireGuard IP entry.
  - Build QR-code / pairing-code flow exchanging a pinned TLS certificate fingerprint and scoped bearer token (read-only by default; explicit per-host opt-in for remote dev-server stop).
  - Build **Fleet Overview** and machine switcher in macOS & Windows dashboards.
- **Exit Criteria:** A laptop monitors a remote macOS/Windows host live over both local Wi-Fi (mDNS) and Tailscale with pinned TLS and read-only enforcement.

#### Milestone 8: Away-From-Home P2P/Relay & Mobile Companion Apps
- **Scope:**
  - **Tier 2 (P2P):** Deploy Cloudflare Worker WebRTC signaling service for STUN/ICE DataChannel hole-punching (E2E encrypted device-to-device).
  - **Tier 3 (Pro Relay):** Deploy Cloudflare Durable Objects ephemeral stateless relay for strict symmetric NATs (active only while viewer is open; zero stored telemetry).
  - **Mobile Apps (`mobile/`):**
    - Scaffold iOS (SwiftUI — can share models/protocol code with `ArgusCore`) and Android (Kotlin / Jetpack Compose).
    - Implement QR pairing, live multi-machine Fleet Overview, thermal/resource alerts, and opt-in remote port inspection/stop.
- **Exit Criteria:** Direct P2P and Pro relay failover work across cellular/restricted Wi-Fi, and both iOS and Android companions pair via QR and stream live host telemetry.

---

## 4. Suggested Immediate Next Actions

1. **Bootstrap M0 now:** Create `.gitignore`, untrack `.DS_Store`, scaffold `shared/` + `macos/Packages/ArgusCore` + `docs/adr/`, and write `shared/schema/v1.sql`.
2. **Run the M1 Apple Silicon telemetry spike** before writing any `SMAppService` helper code so you know empirically which sensors work unprivileged on your target Macs.
3. **Keep `TODO.md` synced** as a quick checkbox tracker while using this `ROADMAP.md` for milestone order, setup conventions, and exit criteria.
