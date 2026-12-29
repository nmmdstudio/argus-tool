# Argus

**Argus** is a lightweight, offline-first system monitor and developer utility for **macOS**, **Linux** (Arch & Debian/Ubuntu), and **Windows**, with **iOS** and **Android** companion apps. Named after *Argus Panoptes*, the hundred-eyed watchman of Greek mythology, it combines real-time hardware telemetry, developer port controls, and private multi-device monitoring in a single low-overhead tool.

## Features

### System & Hardware Monitoring
- **Compute:** Real-time CPU, GPU, NPU, and RAM utilization.
- **Thermals & Display:** Hardware temperature sensors and screen brightness tracking.
- **Network:** Live upload/download speeds and interface throughput.
- **Always-Visible UI:** Compact menu-bar (macOS) and system-tray (Windows) stat icons, a quick-glance popover, and a full dashboard window.

### Developer Toolkit
- **Port Monitor:** Inspect live and listening TCP/UDP ports with port-to-project mapping.
- **Safe Process Control:** Stop local development servers directly from the popover, scoped to user-owned processes with safeguards against system processes.
- **Package Updates:** Track outdated local packages (Homebrew on macOS; `pacman` / `apt` on Linux; `winget` / `Scoop` on Windows).

### Multi-Device Monitoring (Fleet View)
- **Monitor All Your Machines:** View live stats from your home servers (e.g., a Mac Studio AI host or Windows gaming/media rig) on your primary laptop or phone.
- **Works Locally & Remotely:** Connects directly over your local network (mDNS), over your own mesh VPN (Tailscale / WireGuard), via peer-to-peer WebRTC (planned), or through an optional Pro stateless relay when behind strict firewalls—with no cloud database storing your metrics.

### Local AI & Usage (Phase 6)
- **Local AI Station:** Live decode/prefill tokens/sec, time-to-first-token, resident models and memory for Ollama, llama.cpp, LM Studio, MLX and vLLM; one-line bottleneck hint; fixed-prompt speed test; load/unload models.
- **Coding-Agent Usage:** Token and cost totals for Claude Code, Codex, Cursor and Gemini CLI read from local logs, by day and project, with quota-window countdowns.

### Workstation & Infrastructure (Phase 6)
- **Containers & VMs:** Docker/OrbStack/Podman containers and UTM, Parallels, Lima/Colima, Multipass, WSL2 and Proxmox guests with state, resources, logs and start/stop.
- **Tailscale Devices:** Tailnet peers with online state, direct vs relay (DERP) path, latency and key expiry; Copy SSH, Wake-on-LAN and Screen Sharing.
- **Workstation Health:** Toolchain drift across machines, repos with unpushed work, expiring dev certs and signing profiles, backup age, build timings, reclaimable dev caches.
- **Command Palette:** `⌘K` / `Ctrl K` to jump to any port, process, device or action.

### Calm by Design
- **Weekly digest** (opt-in), **forecast alerts** ("disk full in ~9 days") with quiet hours and batching, and personal **benchmark history**. No streaks, badges or engagement notifications.

### Privacy & Data
- **Offline-First Metrics:** All hardware and system telemetry stays 100% on your device in local SQLite—never uploaded.
- **Minimal Active-Device Count:** To understand adoption across platforms, Argus sends only a randomly generated per-install UUID and platform type (`macos`, `linux`, `windows`, `ios`, `android`). No personal, hardware, or usage data is collected, and you can opt out in Settings.
- **Data Export:** Export historical metrics to CSV or JSON for external analysis and benchmarking.

## Platform Support

| Platform | Form Factor | Status |
| :--- | :--- | :--- |
| **macOS** (Apple Silicon & Intel) | Menu-bar agent + Main dashboard + Fleet + Host Mode | Implemented (Liquid Glass, 43/43 tests, builds green) |
| **iOS** | Companion app (Tier 1 LAN/Tailscale viewer) | Implemented (Liquid Glass, simulator build green) |
| **Linux** (Arch & Debian/Ubuntu) | GTK4/libadwaita app + `/proc`/`/sys` + Host Mode | Implemented (76/76 Python tests green; GUI runtime on Linux) |
| **Windows** (10 / 11) | WinUI 3 Fluent 2 app + tray flyout + Sensor Service | Scaffolded (148/148 static checks; `dotnet` build pending Windows/CI) |
| **Android** | Companion app (Material 3 Expressive viewer) | Implemented (unit tests & debug APK build green) |
| **Cloudflare Infra** | Analytics ping, WebRTC signaling, Pro stateless relay | Implemented (36/36 `node --test` tests green; deploy pending) |

## Architecture Overview

Argus uses pure-native per-platform UI, storage, and sensor implementations built against shared contracts (`shared/` SQLite schema, export formats, and sync protocol)—no shared Rust/FFI runtime. Within the Apple ecosystem, **macOS and iOS share Swift models and `sync-v1` protocol code** via `ArgusShared`. Each desktop platform separates the lightweight tray/menu-bar agent, the main dashboard app, and (where required) a minimal privileged helper/service for hardware sensor access.

See [`ARCHITECTURE.md`](./ARCHITECTURE.md) for full platform breakdowns, IPC boundaries, multi-device remote connectivity, and analytics design.

## Repository Structure

```text
argus/
├── macos/               # Swift / SwiftUI / AppKit app, ArgusShared (macOS+iOS), ArgusCore, and helper
├── linux/               # GTK4/libadwaita app, tray agent, and sensor collector (Arch & Deb)
├── windows/             # WinUI 3 desktop app, tray flyout, and sensor service
├── mobile/              # iOS (SwiftUI) & Android (Kotlin/Compose) companions
├── shared/              # Shared SQLite schema, export formats, and sync protocol specs
├── infra/               # Cloudflare Workers: analytics ping, signaling, Pro relay
├── docs/                # ADRs, design system (docs/design/SYSTEM.md, TASTE.md, mockup.html)
├── ARCHITECTURE.md      # Cross-platform system architecture
├── ROADMAP.md           # Milestones and exit criteria
├── TODO.md              # Checkbox task tracker
└── README.md
```

## Getting Started

> **Note:** Build instructions will be finalized as each platform target is scaffolded.

### Prerequisites
- **macOS & iOS:** Xcode 16+, macOS 15+ / iOS 18+ SDKs, Apple Developer ID (for macOS notarization and privileged helper signing).
- **Linux:** Native toolchain targeting Arch Linux (`.pkg.tar.zst`) and Debian/Ubuntu (`.deb`).
- **Windows:** Visual Studio 2022 / Windows App SDK (.NET 9 + WinUI 3), Windows 10/11 SDK.

### Local Setup
1. Clone the repository:
   ```bash
   git clone https://github.com/<your-username>/argus.git
   cd argus
   ```
2. Open the platform workspace you are working on (`macos/`, `linux/`, `windows/`, or `mobile/`) and follow its README.
3. Review [`TODO.md`](./TODO.md) for current milestones and open tasks.

## Distribution & Licensing

- **Desktop Distribution:** Distributed directly outside app store sandboxes (Developer ID + Notarization on macOS; code-signed installer on Windows) to support low-level hardware sensors and process management.
- **Model:** Core system monitoring is free; advanced developer workflows, extended analytics, and optional cloud relay fallback are planned as Pro features.
- **License:** TBD (see `LICENSE` once finalized).