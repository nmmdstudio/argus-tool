# Argus — System Architecture Overview

## 1. Design Principles

Argus is built around five core principles:

1. **Pure-Native Per-Platform Stacks:** Each OS family uses native UI, storage, and system APIs implementing the shared contracts in `shared/` (SQLite schema, export formats, sync protocol)—avoiding a cross-platform Rust/FFI runtime. Within Apple platforms, **macOS and iOS share Swift models and sync code** via `ArgusShared`.
2. **Least-Privilege Separation:** Sensitive hardware sensor reads run in an isolated privileged helper/service where required by the OS; the UI and tray agents run strictly in user space.
3. **Offline-First Storage:** All historical telemetry is stored locally in SQLite using a shared schema across platforms, with no cloud database storing user metrics.
4. **Zero-to-Low-Cost Multi-Device Sync:** Users can monitor multiple machines they own (locally or away from home) using direct LAN/VPN connections (no Tailscale SDK required), peer-to-peer WebRTC, and an optional Pro stateless relay fallback.
5. **Privacy-Respecting Analytics:** The only outbound analytics data is a random per-install UUID and platform type to count active devices—no personal, hardware, or usage telemetry.

---

## 2. High-Level System Diagram

```text
+-------------------------------------------------------------------------+
|                       DESKTOP HOST (macOS / Linux / Windows)                  |
|                                                                         |
|  +-----------------------+          +--------------------------------+  |
|  |   Main Dashboard App  |          |  Menu-Bar / System-Tray Agent  |  |
|  |   (1200x800 Window)   |          |  (Live Icons + 360x560 Popover)|  |
|  +-----------+-----------+          +---------------+----------------+  |
|              |                                      |                   |
|              +------------------+-------------------+                   |
|                                 |                                       |
|                                 v                                       |
|              +--------------------------------------+                   |
|              |      Core Engine & Collector Bus     |                   |
|              | (Polling, Ports, Export, Sync, Ping) |                   |
|              +------+------------------------+------+                   |
|                     |                        |                          |
|        (XPC / Named Pipes)             (Local Read/Write)               |
|                     |                        |                          |
|                     v                        v                          |
|  +---------------------------+   +-----------------------------------+  |
|  | Privileged Sensor Helper  |   |      Local SQLite Database        |  |
|  | (Temps, GPU/NPU, Power)   |   |  (Time-series metrics & config)   |  |
|  +---------------------------+   +-----------------------------------+  |
|                                                                         |
|     | (LAN / Tailscale / P2P WebRTC / Optional Pro Relay)               |
+-----|-------------------------------------------------------------------+
      |
      +---> Viewer Desktops (e.g., MacBook Air) & Mobile Apps (iOS / Android)
      |
      +---> Minimal Analytics Endpoint ({ install_id, platform } only)
```

---

## 3. macOS Architecture

### Stack

- **Language & UI:** Swift, SwiftUI (dashboard & popover), AppKit (menu-bar `NSStatusItem` management for reliable live stat rendering and macOS menu-bar visibility handling).
- **Swift Package (`macos/Packages/ArgusCore`):** Split into two targets:
  - **`ArgusShared`** (`.macOS` + `.iOS`): Platform-agnostic `Codable` metric snapshot models, `sync-v1` protocol frames, QR pairing payload, and WebSocket/TLS fingerprint pinning helpers shared directly with the iOS companion app.
  - **`ArgusCore`** (`.macOS` only): `Collector` protocol, telemetry collectors, `PortMonitor`, SQLite persistence, export utilities, and Host Mode TLS WebSocket server.

### Components

1. **Main Dashboard App (`Argus.app`)**
   - 1200×800 SwiftUI window for historical charts, hardware breakdowns, Fleet Overview (multi-device view), port-to-project tables, package updates, and export controls.
2. **Menu-Bar Agent**
   - Lightweight background agent rendering live stat icons (CPU, RAM, network, temps) and a 360×560 quick-action popover.
3. **Privileged Helper Daemon (`SMAppService`)**
   - Minimal root-scoped helper installed on demand and accessed over **XPC**.
   - Handles only hardware calls that require elevated permissions (e.g., Apple Silicon GPU/NPU telemetry and SMC/IOKit temperature sensors).

### Telemetry & Developer APIs

- **CPU / RAM / Network:** Mach host APIs (`host_statistics64`), `sysctl`, and BSD interface counters (`getifaddrs`).
- **GPU / NPU / Thermals:** IOKit / Apple Silicon telemetry via the privileged helper.
- **Brightness:** CoreDisplay / IOKit display services.
- **Ports & Processes:** `libproc` (`proc_pidinfo`, `proc_pidfdinfo`) to map listening TCP/UDP sockets to PIDs, executable paths, and working directories (for port-to-project mapping).
- **Package Updates:** Local `brew outdated --json` execution (no private Homebrew internals).

### Distribution

- Direct distribution outside the Mac App Store using **Developer ID signing**, Hardened Runtime, Apple **Notarization**, and Sparkle for auto-updates.

---

## 4. Windows Architecture (Scaffolded — Phase 4; build verified on Windows CI)

### Stack

- **Language & UI:** C# / .NET 9 with **WinUI 3** (Windows App SDK, proposed in `docs/adr/0005-windows-stack.md`) for low memory overhead and native Windows 11 styling.
- **Shared Contract:** Implements the same SQLite schema, export formats, and `sync-v1` protocol as macOS and Linux.

### Components

1. **Main Dashboard App**
   - Feature-parity desktop window for historical telemetry, Fleet Overview, port management, package updates, and CSV/JSON export.
2. **System-Tray Agent**
   - Resident tray process displaying live stat icons and a compact flyout popover anchored to the taskbar.
3. **Windows Sensor Service**
   - Lightweight Windows Service communicating with the user-space app over **Named Pipes** (with ACLs restricted to the signed client).
   - Isolates elevated hardware sensor polling from the UI process.

### Telemetry & Developer APIs

- **CPU / RAM:** Performance Data Helper (PDH) counters and Win32 `GlobalMemoryStatusEx`.
- **GPU / NPU:** DXGI / PDH GPU Engine counters and Windows NPU performance counters (DirectML / Compute Device counters on Copilot+ / NPU-equipped systems).
- **Thermals:** Hardware sensor queries via the privileged Windows Service (using a signed, kernel-safe hardware monitoring library).
- **Brightness:** WMI (`WmiMonitorBrightness`) and Monitor Configuration API (`GetMonitorBrightness`) for external DDC/CI displays.
- **Network:** IP Helper API (`GetIfTable2`).
- **Ports & Processes:** `GetExtendedTcpTable` / `GetExtendedUdpTable` combined with `QueryFullProcessImageName` and process working-directory inspection.
- **Package Updates:** Local CLI integration with `winget upgrade` and/or `scoop status`.

### Distribution

- Code-signed installer (**MSIX** or Inno Setup) with an integrated auto-updater, distributed directly to avoid UWP/Store sandbox restrictions on hardware sensors and process management.

---

## 5. Shared Data & Storage Layer

All desktop platforms (macOS, Linux, Windows) write to a local **SQLite** database in WAL (Write-Ahead Logging) mode to prevent UI stalls during concurrent reads and writes.

### Retention & Downsampling

- **High-Resolution Tier:** 1–2 second samples retained for the last 24 hours.
- **Aggregated Tier:** 1-minute and 15-minute rollups (min/avg/max) retained for 30+ days to keep database size small.
- **Export:** On-demand export to **CSV** and **JSON** using identical column/field names across platforms so external analysis scripts work seamlessly.

---

## 6. Multi-Device Remote Monitoring & Companion Apps

Argus supports monitoring multiple user-owned machines (e.g., a Mac Studio AI server, a Linux box, or a Windows gaming/media server) from a primary laptop and mobile companion apps (iOS in SwiftUI — **v0.1 prototype**, Android in Kotlin/Jetpack Compose — **Phase 5**).

### Host & Viewer Model

- **Host Mode:** Any desktop running Argus can optionally enable its encrypted telemetry endpoint, serving live metrics (~1–2 KB/s JSON), recent SQLite history, and (if opted in) port controls.
- **Viewer Mode:** Desktop and mobile clients can pair with multiple hosts and display them in a unified **Fleet Overview**.

### Progressive Connection Tiers (Zero-to-Low Server Cost)

1. **Tier 1 — Direct LAN & Personal Mesh VPN (v0.1 Prototype, $0 developer infra):**
   - On the same local network, hosts advertise via **mDNS / Bonjour** (`_argus._tcp.local.`).
   - Away from home (5G, café Wi-Fi, etc.), viewers connect directly to the host's **Tailscale, WireGuard, or ZeroTier** private IP using the exact same TLS WebSocket/HTTPS endpoint (`wss://<host>:48291/argus/v1`) — **no Tailscale SDK integration is required**.
   - Pairing QR codes carry an ordered `hosts` list that can include both the host's LAN IP and an auto-detected Tailscale `100.64.0.0/10` IP from local interfaces.
2. **Tier 2 — Peer-to-Peer WebRTC DataChannels (Post-MVP, near-$0 developer infra):**
   - For zero-config remote access without a VPN, a lightweight serverless signaling worker (e.g., Cloudflare Worker) exchanges connection handshakes so the host and viewer establish a direct, end-to-end encrypted P2P connection via STUN/ICE hole-punching.
   - Telemetry streams directly device-to-device without passing through developer servers.
3. **Tier 3 — On-Demand Stateless Relay (Optional Pro Fallback):**
   - For restrictive corporate or university firewalls (symmetric NAT) where P2P fails, an ephemeral relay (e.g., Cloudflare Durable Objects) forwards encrypted JSON packets _only while_ a viewer has the dashboard open.
   - Zero historical data is ever stored on the relay; the host's local SQLite database remains the single source of truth.

### Pairing & Permissions

- **Pairing:** One-time QR code or pairing code exchanges a pinned TLS certificate fingerprint and a scoped bearer token.
- **Permissions:** Paired viewers are read-only by default; remote port termination requires explicit opt-in on each host.

---

## 7. Security & Safety Model

- **Scoped Process Termination:** Argus only allows killing processes owned by the current user. Stopping system or unfamiliar processes requires an explicit confirmation dialog.
- **Minimal Privileged Surface:** The macOS XPC helper and Windows Sensor Service expose a strict, read-only telemetry allowlist—no arbitrary command execution.
- **End-to-End Encrypted Sync:** All multi-device streams use TLS with certificate pinning and scoped tokens.

---

## 8. Minimal Active-Device Analytics

Argus does not collect usage telemetry, crash dumps, or hardware profiles. The only outbound analytics call is a lightweight active-device heartbeat used to count total users by platform.

- **Payload:** `{ "install_id": "<random-uuid-v4>", "platform": "macos | linux | windows | ios | android" }`
- **ID Generation:** A random UUIDv4 generated once on first launch and stored locally—never derived from hardware IDs, MAC addresses, or user accounts.
- **Frequency:** Sent once per app launch (throttled to at most once every 24 hours).
- **Server-Side Handling:** Upserts `(install_id, platform, last_seen_date)` without storing IP addresses, user agents, or request headers.
- **User Control:** Users can disable the active-device ping at any time in Settings.

---

## 9. Linux Architecture (Implemented — Arch & Debian/Ubuntu, Phase 3)

### Stack & Scope
- Native Linux desktop app, system-tray agent, and optional minimal sensor helper implementing the exact contracts in `shared/` (SQLite schema, `export-v1`, `sync-protocol-v1`, `analytics-ping-v1`).
- Specific UI toolkit and implementation language will be locked in a dedicated Linux ADR before Phase 3 kickoff.

### Telemetry & Developer APIs
- **CPU / RAM / Thermals / Brightness / Network:** `/proc` (`stat`, `meminfo`, `net/dev`) and `/sys` (`hwmon`, `class/backlight`, GPU sysfs counters / vendor APIs).
- **Ports & Processes:** `/proc/net/tcp*`, `/proc/net/udp*`, `/proc/<pid>/fd`, and `/proc/<pid>/cwd` for port-to-project mapping and UID-scoped process control.
- **Package Updates:** `pacman` / `checkupdates` (Arch Linux) and `apt` (Debian/Ubuntu).

### Packaging
- Native packages for **Arch Linux** (`.pkg.tar.zst` / PKGBUILD) and **Debian/Ubuntu** (`.deb`).

---

## 10. Developer Workstation Modules (Phase 6)

New features are **modules** behind one interface so every platform implements the same
contract and the UI stays generic.

```text
Module (per platform, user space unless noted)
  id, displayName, availability() -> available | notInstalled | needsPermission
  sample(every: interval) -> ModuleSnapshot      // pushed onto the Collector Bus
  actions: [ModuleAction]                        // each declares risk: read | local-write | destructive
```

| Module | Source of truth (no SDKs, no scraping of web UIs) | Interval | Actions |
|--|--|--|--|
| `localai` | Ollama `/api/ps`, `/api/tags`; llama.cpp `/metrics` + `/slots`; LM Studio `/v1/models`; MLX/vLLM `/metrics` (Prometheus); process RSS + GPU memory from core collectors | 2 s | load / unload model, restart engine (local-write), speed test (fixed prompt, token cap) |
| `usage` | Local logs only: `~/.claude/projects/**/*.jsonl`, `~/.codex/sessions`, Cursor/Gemini CLI local usage files; pricing table shipped with app, user-editable | 60 s, file watch | none (read) |
| `containers` | Docker/OrbStack/Podman Engine API on the local Unix socket / named pipe | 5 s | start, stop, restart, tail logs |
| `vms` | `utmctl`, `prlctl`, `limactl list --json`, `colima status -j`, `multipass list --format json`, `wsl -l -v`, Proxmox API token (opt-in) | 10 s | start, stop (destructive confirm) |
| `tailnet` | `tailscale status --json` + `tailscale ping` (CLI, no SDK); route detection per `DESIGN.md` | 15 s | copy SSH, Wake-on-LAN (allowlisted MACs), open Screen Sharing/RDP/VNC |
| `workstation` | toolchain `--version` probes, `brew outdated --json`, git status of user-listed roots, `security find-identity`, mkcert CA, Time Machine `tmutil` / restic snapshots, build-time hooks (opt-in shell hook writes to a local FIFO) | 5–30 min | reveal in Finder/Explorer, open repo |
| `storage` | volume stats, SMART/NVMe wear (helper on Linux/Windows), reclaimable cache sizes | 30 min | reveal, clean selected cache (destructive confirm, moves to Trash) |
| `digest` | local SQLite rollups only | weekly | export Markdown / image card |

Rules:
- **No new privileges.** Modules run in the agent's user context. Anything needing root reuses the existing helper with a new read-only method, reviewed via ADR.
- **Remote actions** over `sync-v1` require `rw` pairing and are limited to the action's declared risk; `destructive` actions are never available remotely for VMs and storage.
- **Usage data never leaves the device** and is not included in sync frames unless the user enables "Share usage with my devices".
- **Sync extension:** `sync-v1` gains optional `modules` object in `snapshot` frames (additive; old viewers ignore it). Specified in `shared/specs/sync-protocol-v1.md` §modules (to be added).
- **Schema:** new tables `module_samples(module, ts, key, value)` and `events(ts, module, kind, text)` in `shared/schema/v2.sql` with a forward migration from v1; same rollup policy as metrics.

## 11. UI Architecture

- One theme file per platform implements `docs/design/SYSTEM.md` tokens; views reference tokens only.
- Screens are composed from the shared component set (`SYSTEM.md` §4); a new screen must map to the feature-to-screen table (§8) before implementation.
- Agents follow `docs/design/TASTE.md` and attach light/dark screenshots to every UI PR.
