# ADR-0005: Windows Stack

- Status: Accepted — 2026-12-28 (spike output re-validated during the M5 Windows scaffold)
- Date: 2026-12-28
- References: `ROADMAP.md` §1.3 & §2 (ADR-005), `ARCHITECTURE.md` §4, `docs/design/DESIGN.md` §1 & §3, ADR-0003, ADR-0004

## Context

macOS is committed to Swift. Windows needs native tray support, hardware counters (PDH/DXGI/IP Helper), a privileged Windows Service, and a signed installer — while implementing the exact contracts in `shared/` (SQLite schema, export spec, sync protocol). Options considered: (a) C#/.NET + WinUI 3, (b) Rust core + native Win32 shell, (c) cross-platform UI toolkit.

## Decision

Commit to **C# / .NET 9 + WinUI 3 (Windows App SDK)**. The stack is pinned as follows:

| Layer | Pin |
| --- | --- |
| Runtime / language | .NET 9 — `net9.0` (core + tests), `net9.0-windows` (service), `net9.0-windows10.0.22621.0` (app, min platform `10.0.19041.0`); C# 13; `Nullable` + `ImplicitUsings` enabled |
| UI | WinUI 3 / Windows App SDK — **API floor 1.7** (where the `TitleBar` control landed; 1.7 left support in March 2026). Build on the current stable **2.x line: `Microsoft.WindowsAppSDK` 2.0.1**. Fluent 2: `MicaBackdrop(Kind = BaseAlt)` main window, `DesktopAcrylicBackdrop` tray flyout, `ThemeResource`-resolved role brushes only (DESIGN.md §1.3 / §3) |
| Storage | `Microsoft.Data.Sqlite` 9.0 against `shared/schema/v1.sql` verbatim — WAL mode with the exact pragma profile of ADR-0003 (`auto_vacuum = INCREMENTAL`, `journal_mode = WAL`, `busy_timeout = 5000`, `synchronous = NORMAL`), single writer, 1m→15m rollups, 24h/30d pruning. Default DB: `%LOCALAPPDATA%\Argus\metrics.sqlite` |
| Privileged telemetry | `Argus.SensorService` (Windows Service via `Microsoft.Extensions.Hosting.WindowsServices` 9.0) exposing a **read-only telemetry allowlist** over an ACL-restricted Named Pipe (`ArgusSensorPipe`) — pipe ACL grants read/write to **authenticated local users only**; no arbitrary commands, no writes, no process control. `Argus.App` consumes it through `Argus.Core.GpuNpuSensorClient` with a graceful `null` fallback when the service is absent (`NamedPipeServerStreamAcl` is inbox in the .NET 6+ runtime — no extra package) |
| Sensor APIs | CPU via P/Invoke `GetSystemTimes`; RAM via `GlobalMemoryStatusEx`; network via `NetworkInterface` byte counters; brightness via WMI `WmiMonitorBrightness` (`System.Management` 9.0) with an injectable seam; GPU/NPU/thermals via the Sensor Service pipe (PDH GPU-engine and NPU counters remain a documented seam, validated on Copilot+ hardware before enabling) |
| Ports / processes | IP Helper `GetExtendedTcpTable` / `GetExtendedUdpTable` + `QueryFullProcessImageNameW`; project resolution per ADR-004 (`ResolveProjectName` walking up to `.git`, `Package.swift`, `package.json`, `Cargo.toml`, `pyproject.toml`) |
| Packages | `winget upgrade --include-unknown --disable-interactivity` and `scoop status` CLI parsers (`PackageUpdateChecker`) |
| Sync host | Embedded TLS WebSocket listener (`sync-v1`): raw `TcpListener` + `SslStream` with a self-signed **RSA 2048** `CertificateRequest` identity cached as `%LOCALAPPDATA%\Argus\host-identity.pfx`, SHA-256 hex fingerprint pinned at pairing, 32-byte base64url bearer token (`host-token`), constant-time `Authorization: Bearer` validation, `ro`/`rw` stop enforcement, `RotateToken()` |
| Installer + updates | **Inno Setup** (`packaging/Argus.iss`) + **Velopack** auto-update packaging |

**Why Inno Setup over MSIX:** MSIX cannot register classic Windows Services cleanly and constrains the auto-updater story; the Sensor Service is a hard requirement, and Velopack's update model (full-delta self-contained releases) works naturally against an Inno-installed, unpackaged (`WindowsPackageType=None`, self-contained Windows App SDK) app. The trade-off is giving up MSIX's integrity/identity guarantees — acceptable for v0.1; revisit code-signing before wider distribution.

## Solution layout (`windows/`)

- `Argus.sln` — `Argus.Core` (net9.0, contracts library), `Argus.SensorService` (net9.0-windows), `Argus.App` (net9.0-windows10.0.22621.0, WinUI 3 dashboard + tray), `Argus.Core.Tests` (net9.0, xUnit). `Directory.Build.props` pins C# 13 / nullable / implicit usings / `TreatWarningsAsErrors=false` / version `0.1.0`.

## Rejected alternatives

- *Rust + Win32 shell:* first-class interop but adds an FFI boundary and a second systems language for no contract benefit — the shared contracts are data formats, not shared code.
- *Cross-platform toolkit (Flutter/Electron):* breaks the native-first principle and complicates privileged sensor access and process management.
- *MSIX packaging:* rejected for the service/auto-update reasons above.

## Consequences

**Positive:** one language for the whole Windows side; mature P/Invoke/WMI/Named-Pipes interop; data contracts stay identical to macOS (same DDL, same CSV/JSON export, same `sync-v1` frames, same analytics ping).

**Negative / risks:**

- WinUI 3 has no tray API — the tray icon is Win32 `Shell_NotifyIcon` interop (`Argus.App.TrayIconController`); spikes validated the message-only-window pattern.
- Mica/Acrylic are Windows 11 only; the app must look correct on the Windows 10 solid-backdrop fallback (DESIGN.md §3.1).
- Windows exposes no public API for another process's working directory; project resolution walks up from the process image path, so dev servers launched from a shared runtime (e.g. a global `node.exe`) resolve no project. Documented limitation; revisitable via ETW/namespace surgery if it matters in practice.
- NPU counters (PDH/DirectML) are unverified on target Copilot+ hardware — the pipe protocol carries the data but the service reports `null` until validated.

## Follow-ups

- [x] Confirm `Microsoft.Data.Sqlite` supports the WAL/pragma profile from ADR-0003. (Yes — all four pragmas applied at open; exercised by `Argus.Core.Tests`.)
- [x] Decide MSIX vs Inno Setup with auto-updater implications. (Inno Setup + Velopack; see above.)
- [ ] Verify NPU counters (PDH / DirectML / Compute) on target Copilot+ hardware and light up the service seam.
- [ ] Revisit mDNS/Bonjour advertisement on Windows (no SDK bundled; Tier 1 pairing works over LAN/Tailscale IPs and QR payloads meanwhile).
- [ ] Code signing for the installer + Velopack feeds before public distribution.
