# Argus — Project TODO & Roadmap

## Phase 0: Project Setup & Shared Foundations

- [ ] Finalize brand name, domain, and bundle/package identifiers
- [ ] Initialize monorepo structure (`macos/`, `windows/`, `mobile/`, `shared/`, `docs/`)
- [ ] Define shared SQLite schema for historical metrics (CPU, GPU, NPU, RAM, thermals, brightness, network)
- [ ] Define standard CSV and JSON export schemas
- [ ] Design minimal active-device ping endpoint (`install_id` UUIDv4 + `platform` only, no IP logging, with Settings opt-out)
- [ ] Draft multi-device sync protocol specification (LAN, VPN, P2P WebRTC, and stateless relay fallback)
- [ ] Finalize Figma designs (menu-bar/tray icons, 360×560 popover, 1200×800 main dashboard, Fleet Overview)

## Phase 1: macOS MVP (Swift / SwiftUI / AppKit)

### Core & Architecture

- [ ] Create `ArgusCore` Swift package (models, `Collector` protocol, SQLite storage layer)
- [ ] Scaffold Xcode workspace with 3 targets: Main App, Menu-Bar Agent, Privileged Helper Daemon
- [ ] Set up XPC communication between the app/agent and the privileged helper

### Hardware & System Telemetry

- [ ] Implement CPU and RAM utilization collectors
- [ ] Implement GPU and NPU utilization collectors (Apple Silicon / IOKit)
- [ ] Implement temperature sensor readings via privileged helper
- [ ] Implement screen brightness tracking
- [ ] Implement live network upload/download speed collector

### Developer Toolkit

- [ ] Build live and listening TCP/UDP port scanner
- [ ] Add port-to-project mapping (resolve working directory / repo name from PID)
- [ ] Implement safe process termination (user-owned processes only, confirmation prompt for system processes)
- [ ] Add Homebrew outdated packages checker (via local `brew` CLI JSON output)

### UI, Storage & Distribution

- [ ] Build AppKit menu-bar status items with live stat icons (handle macOS menu-bar hiding quirks)
- [ ] Build 360×560 SwiftUI popover for quick metrics and port controls
- [ ] Build 1200×800 SwiftUI main dashboard with historical charts
- [ ] Implement local SQLite retention policies and CSV/JSON data export
- [ ] Integrate minimal active-device heartbeat (`install_id` + `platform`) with Settings opt-out
- [ ] Configure Developer ID signing, hardened runtime, and Apple notarization
- [ ] Integrate auto-updater (e.g., Sparkle)

## Phase 2: Windows MVP

### Core & Architecture

- [ ] Finalize Windows implementation stack (e.g., C# / WinUI 3 or Rust + native UI)
- [ ] Scaffold 3 components: Main Dashboard App, System Tray Agent, Windows Sensor Service
- [ ] Set up local IPC (Named Pipes / local gRPC) between UI and Sensor Service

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

### UI, Storage & Distribution

- [ ] Build system-tray agent with live stat icons and flyout popover
- [ ] Build main dashboard window matching macOS feature parity
- [ ] Connect to shared SQLite schema and implement CSV/JSON export
- [ ] Integrate minimal active-device heartbeat (`install_id` + `platform`) with Settings opt-out
- [ ] Set up code signing and installer packaging (MSIX / Inno Setup) + auto-updater

## Phase 3: Polish, Pro Features & Monetization

- [ ] Define Free vs. Pro feature boundaries
- [ ] Integrate cross-platform licensing and payment provider (e.g., Lemon Squeezy / Paddle)
- [ ] Add customizable alert thresholds (high temp, high RAM/CPU, port conflict notifications)
- [ ] Add long-term trend views and benchmark comparison mode
- [ ] Optimize idle CPU/RAM footprint across both desktop platforms

## Phase 4: Multi-Device Remote Monitoring & Companion Apps

### Multi-Device Host & Viewer Core

- [ ] Add "Host Mode" and "Viewer Mode" settings to macOS and Windows apps
- [ ] Implement local LAN discovery (mDNS / Bonjour) and manual Tailscale/WireGuard host pairing
- [ ] Add QR-code pairing with pinned TLS certificate fingerprint and scoped bearer token
- [ ] Build lightweight TLS WebSocket/HTTPS telemetry stream on desktop hosts
- [ ] Build Fleet Overview and multi-machine switcher in desktop dashboards

### Away-From-Home Connectivity

- [ ] Implement serverless WebRTC signaling worker (e.g., Cloudflare Worker) for direct P2P hole-punching
- [ ] Implement optional Pro on-demand stateless relay fallback for strict NAT/firewall networks

### iOS & Android Companion Apps

- [ ] Scaffold iOS (SwiftUI) and Android (Kotlin / Jetpack Compose) companion apps
- [ ] Build live remote hardware dashboard for multiple paired machines
- [ ] Add push/local alerts for thermal or resource spikes
- [ ] Add remote port inspection and opt-in safe dev-server stop controls
