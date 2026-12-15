# Argus

**Argus** is a lightweight, offline-first system monitor and developer utility for **macOS** and **Windows**, with planned **iOS** and **Android** companion apps. Named after *Argus Panoptes*, the hundred-eyed watchman of Greek mythology, it combines real-time hardware telemetry, developer port controls, and private multi-device monitoring in a single low-overhead tool.

## Features

### System & Hardware Monitoring
- **Compute:** Real-time CPU, GPU, NPU, and RAM utilization.
- **Thermals & Display:** Hardware temperature sensors and screen brightness tracking.
- **Network:** Live upload/download speeds and interface throughput.
- **Always-Visible UI:** Compact menu-bar (macOS) and system-tray (Windows) stat icons, a quick-glance popover, and a full dashboard window.

### Developer Toolkit
- **Port Monitor:** Inspect live and listening TCP/UDP ports with port-to-project mapping.
- **Safe Process Control:** Stop local development servers directly from the popover, scoped to user-owned processes with safeguards against system processes.
- **Package Updates:** Track outdated local packages (Homebrew on macOS; winget/Scoop on Windows).

### Multi-Device Monitoring (Fleet View)
- **Monitor All Your Machines:** View live stats from your home servers (e.g., a Mac Studio AI host or Windows gaming/media rig) on your primary laptop or phone.
- **Works Locally & Remotely:** Connects directly over your local network (mDNS), over your own mesh VPN (Tailscale / WireGuard), via peer-to-peer WebRTC (planned), or through an optional Pro stateless relay when behind strict firewalls—with no cloud database storing your metrics.

### Privacy & Data
- **Offline-First Metrics:** All hardware and system telemetry stays 100% on your device in local SQLite—never uploaded.
- **Minimal Active-Device Count:** To understand adoption across platforms, Argus sends only a randomly generated per-install UUID and platform type (`macos`, `windows`, `ios`, `android`). No personal, hardware, or usage data is collected, and you can opt out in Settings.
- **Data Export:** Export historical metrics to CSV or JSON for external analysis and benchmarking.

## Platform Support

| Platform | Form Factor | Status |
| :--- | :--- | :--- |
| **macOS** (Apple Silicon & Intel) | Menu-bar agent + Main dashboard | In Development |
| **Windows** (10 / 11) | System-tray agent + Main dashboard | Planned |
| **iOS & Android** | Companion apps (Remote fleet view & alerts) | Planned (Post-MVP) |

## Architecture Overview

Argus uses a platform-native UI and sensor layer paired with a shared SQLite schema and local storage model. Each desktop platform separates the lightweight tray/menu-bar agent, the main dashboard app, and a minimal privileged helper/service for hardware sensor access.

See [`ARCHITECTURE.md`](./ARCHITECTURE.md) for full platform breakdowns, IPC boundaries, multi-device remote connectivity, and analytics design.

## Repository Structure

```text
argus/
├── macos/               # Swift / SwiftUI / AppKit app, menu-bar agent, and privileged helper
├── windows/             # Native Windows desktop app, tray agent, and sensor service
├── mobile/              # Future iOS & Android companion apps
├── shared/              # Shared SQLite schema, export formats, and sync protocol specs
├── docs/                # Design specs and developer documentation
├── ARCHITECTURE.md      # Cross-platform system architecture
├── TODO.md              # Roadmap and task tracker
└── README.md
```

## Getting Started

> **Note:** Build instructions will be finalized as each platform target is scaffolded.

### Prerequisites
- **macOS:** Xcode 16+, macOS 15+ SDK, Apple Developer ID (for notarization and privileged helper signing).
- **Windows:** Visual Studio 2022 / Windows App SDK (or Rust/C# toolchain depending on final Windows target), Windows 10/11 SDK.

### Local Setup
1. Clone the repository:
   ```bash
   git clone https://github.com/<your-username>/argus.git
   cd argus
   ```
2. Open the platform workspace you are working on (`macos/` or `windows/`).
3. Review [`TODO.md`](./TODO.md) for current milestones and open tasks.

## Distribution & Licensing

- **Desktop Distribution:** Distributed directly outside app store sandboxes (Developer ID + Notarization on macOS; code-signed installer on Windows) to support low-level hardware sensors and process management.
- **Model:** Core system monitoring is free; advanced developer workflows, extended analytics, and optional cloud relay fallback are planned as Pro features.
- **License:** TBD (see `LICENSE` once finalized).