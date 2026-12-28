# Windows — Argus Desktop (Milestone 5)

> **Status:** Scaffolded (ADR-0005 **Accepted**, 2026-12-28). The full
> `shared/` contract surface is implemented and unit-tested; `dotnet build`
> and `dotnet test` run on a **Windows host or Windows CI** (see the
> macOS-authored static-check note below).

Pure-native Windows desktop: **C# / .NET 9 + WinUI 3 / Windows App SDK
(Fluent 2)**. No cross-platform UI toolkit, no Electron, no MSIX.

## Stack (pinned in ADR-0005)

| Layer | Choice |
| --- | --- |
| Runtime / language | .NET 9 (`net9.0`, `net9.0-windows`, `net9.0-windows10.0.22621.0`), C# 13, nullable + implicit usings (see `Directory.Build.props`) |
| UI | WinUI 3, Windows App SDK **2.0.1** (API floor 1.7 — `TitleBar` control), Fluent 2, `MicaBackdrop(Kind=BaseAlt)` main window, `DesktopAcrylicBackdrop` tray flyout |
| Storage | `Microsoft.Data.Sqlite` 9.0 against `shared/schema/v1.sql` (WAL, ADR-0003 pragma profile) at `%LOCALAPPDATA%\Argus\metrics.sqlite` |
| Privileged sensors | `Argus.SensorService` (Windows Service, `Microsoft.Extensions.Hosting.WindowsServices` 9.0) over the ACL-restricted Named Pipe `ArgusSensorPipe` |
| Ports / processes | IP Helper `GetExtendedTcpTable` / `GetExtendedUdpTable` + `QueryFullProcessImageNameW` (ADR-004) |
| Packages | `winget upgrade --include-unknown --disable-interactivity` + `scoop status` parsers |
| Installer / updates | Inno Setup (`packaging/Argus.iss`) + **Velopack** auto-update packaging |

## Solution layout

```
windows/
├── Argus.sln                     # Core, SensorService, App, Core.Tests
├── Directory.Build.props          # C# 13 / Nullable / ImplicitUsings / 0.1.0
├── packaging/Argus.iss            # Inno Setup installer + service registration
├── tools/verify_static.py         # macOS-authored static verification (below)
├── src/
│   ├── Argus.Core/                # net9.0 — shared contracts library
│   │   ├── Models/                #   SystemSnapshot + friends (wire-compatible with macOS)
│   │   ├── Storage/              #   MetricsStore: WAL, ring buffer, 1m→15m rollups, 24h/30d prune
│   │   ├── Export/                #   export-v1 CSV + JSON envelope + filenames
│   │   ├── Sync/                  #   sync-v1 frames, pairing payload, TLS WebSocket host, LAN/Tailscale detector
│   │   ├── Sensors/               #   ArgusSensorPipe wire contract (read-only allowlist)
│   │   ├── Collectors/            #   CPU/RAM (P/Invoke), network, brightness (WMI), GPU/NPU (pipe)
│   │   ├── DevTools/              #   PortMonitor (ADR-004 guards), winget/scoop checker
│   │   └── Analytics/             #   ActiveDevicePing (analytics-ping-v1)
│   ├── Argus.SensorService/       # net9.0-windows — privileged pipe server (version | sensors ops only)
│   └── Argus.App/                 # net9.0-windows10.0.22621.0 — WinUI 3 dashboard + tray
│       ├── MainWindow.xaml        #   1200×800, Mica BaseAlt, TitleBar, NavigationView
│       ├── TrayFlyoutWindow.xaml  #   360×560, Desktop Acrylic, light-dismiss, two-step stop
│       ├── Tray/TrayIconController.cs  # Shell_NotifyIcon interop (WinUI 3 has no tray API)
│       └── Views/                 #   Overview, Hardware, Ports, Updates, Fleet, Remote/Host, Settings
└── tests/Argus.Core.Tests/         # net9.0 xUnit — store, sync codec, dev tools, analytics
```

## Contracts implemented (all of `shared/`)

- **`shared/schema/v1.sql`** — `MetricsStore.cs` embeds the DDL verbatim,
  seeds `schema_migrations` v1 (`v1-baseline`), and mirrors the macOS store:
  WAL + `auto_vacuum=INCREMENTAL` / `busy_timeout=5000` / `synchronous=NORMAL`,
  `availability_mask` bits 0–6, ring buffer (`MaxBuffer = 600`) flushed as one
  transaction, 1m rollups from raw and 15m from 1m (min/avg/max, `SUM` of
  sample counts), 24h raw / 30d rollup pruning with `PRAGMA incremental_vacuum(64)`,
  `1h | 24h | 7d | 30d` history windows with the spec'd fallback chain.
- **`shared/specs/export-v1.md`** — identical CSV columns and JSON envelope to
  macOS; RFC 4180 quoting, `\n` endings, empty cells for NULL (never `0`),
  UTC ISO-8601 timestamps, colon-free suggested filenames.
- **`shared/specs/sync-protocol-v1.md`** — `SyncFrame` (`hello`, `snapshot`,
  `ports_list`, `stop_request`, `stop_result`, `error`) byte-compatible with the
  macOS codec; QR pairing payload (key-sorted compact JSON); self-signed RSA
  2048 identity cached at `%LOCALAPPDATA%\Argus\host-identity.pfx` with SHA-256
  fingerprint pinning; 32-byte base64url bearer token (`host-token`) validated
  in constant time; `ro` default with opt-in `rw` stop enforcement and
  `RotateToken()`. LAN-before-Tailscale candidate hosts (no VPN SDK —
  `100.64.0.0/10` detection from local interfaces).
- **`shared/specs/analytics-ping-v1.md`** — `platform: "windows"` heartbeat:
  UUIDv4 `install_id` seeding, opt-out honored before anything else, 24h
  throttle with negative clock-jump guard, one immediate retry, never throws.

## Build & test (Windows 10 19041+ / Windows 11)

```powershell
# from the repo root (or windows/)
dotnet restore windows\Argus.sln
dotnet build  windows\Argus.sln -c Debug
dotnet test   windows\tests\Argus.Core.Tests

# The WinUI app (unpackaged, self-contained Windows App SDK):
dotnet run --project windows\src\Argus.App

# Release publish for packaging (the app self-hosts the WinAppSDK runtime):
dotnet publish windows\src\Argus.App           -c Release -r win-x64 -o windows\publish\win-x64\Argus.App
dotnet publish windows\src\Argus.SensorService  -c Release -r win-x64 -o windows\publish\win-x64\Argus.SensorService
```

Requirements: .NET 9 SDK, Windows App SDK 2.0.1 (restored via NuGet), and
Windows 10 19041+ (Mica/Acrylic need Windows 11 — on Windows 10 the windows
fall back to solid theme backgrounds, by design).

The Sensor Service can also run interactively during development:

```powershell
dotnet run --project windows\src\Argus.SensorService   # console mode
sc create ArgusSensorService binPath= "<publish path>\Argus.SensorService.exe" start= delayed-auto
sc start  ArgusSensorService
```

The pipe is ACL-restricted to **authenticated local users** and answers only
two read-only operations (`version`, `sensors`) — no arbitrary commands, no
writes, no process control (ADR-0005).

## Packaging & auto-update (Velopack)

Inno Setup produces the classic installer (`packaging/Argus.iss` →
`publish\installer\Argus-0.1.0-setup.exe`) that also registers/unregisters
`ArgusSensorService`. Velopack handles updates:

```powershell
dotnet tool install -g vpk
vpk pack --packId Argus --packVersion 0.1.0 --packDir windows\publish\win-x64\Argus.App `
         --mainBin Argus.App.exe --noPackWarning
```

The app publishes a new Velopack release (full + delta) per version; installed
clients check the update feed and apply full-file, restart-safe updates — the
Windows Service is untouched by app updates and keeps running. MSIX was
rejected because it cannot register classic Windows Services cleanly and
constrains the update model (ADR-0005).

## macOS-authored static-check note

This scaffold was authored on a macOS host **without** the .NET SDK: no
`dotnet build` / `dotnet test` ran here, and they will run on a Windows host
or the Windows CI job. Until then, structural correctness is covered by
`tools/verify_static.py`, which checks:

1. every `.csproj`, `.xaml`, and `.manifest` under `windows/` parses as
   well-formed XML;
2. every project in `Argus.sln` exists on disk with unique GUIDs, complete
   `ProjectConfigurationPlatforms` entries, and resolvable `ProjectReference`
   paths;
3. every `x:Class` in XAML matches its code-behind namespace + class name;
4. `MetricsStore.cs` embeds every table and column from
   `shared/schema/v1.sql`;
5. no files outside `windows/` and `docs/adr/0005-windows-stack.md` were
   modified.

Run it with `python3 windows/tools/verify_static.py` from the repo root.

## Known seams (tracked in ADR-0005 follow-ups)

- **NPU/GPU counters** — the service reports thermal-zone temperature today;
  PDH GPU-engine / NPU counters light up after validation on Copilot+ hardware.
- **mDNS advertisement** — no Bonjour SDK is bundled; pairing works via the QR
  payload's LAN/Tailscale addresses or manual entry (`sync-protocol-v1` §2
  allows transparent mesh-VPN IPs).
- **Project labels** — Windows exposes no public API for another process's
  working directory; v1 resolves projects from the process image path
  (ADR-004 note), which covers self-contained dev servers.
- **Tray icon branding** — v0.1 uses the stock application icon; a branded
  `.ico` lands with the packaging pass.
