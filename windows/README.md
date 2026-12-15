# Windows — Phase 2 (Milestone 5)

> **Status:** Not started. Placeholder with the full M5 checklist.
> The contracts are already fixed in `shared/` — build to those, not to the macOS code.

## Stack (pending ADR-0005 acceptance)

| Layer | Choice |
| --- | --- |
| Language / UI | C# / .NET 9 + WinUI 3 (Windows App SDK) |
| Storage | `Microsoft.Data.Sqlite` against `shared/schema/v1.sql` |
| Contracts | `shared/specs/export-v1.md`, `sync-protocol-v1.md`, `analytics-ping-v1.md` |
| Packaging | MSIX or Inno Setup + Velopack auto-updater |

## Planned Components

- **`Argus.Core/`** — shared-contracts library: SQLite WAL store, rollups, pruning, CSV/JSON exporters, collector interfaces.
- **`Argus.App/`** — 1200×800 WinUI 3 dashboard + system-tray agent with flyout.
- **`Argus.SensorService/`** — privileged Windows Service over ACL-restricted Named Pipes.

## Telemetry API Map (from `ARCHITECTURE.md` §4)

| Metric | Windows API |
| --- | --- |
| CPU / RAM | PDH counters + `GlobalMemoryStatusEx` |
| GPU / NPU | DXGI / PDH GPU Engine counters; DirectML / Compute NPU counters |
| Thermals | Privileged Windows Sensor Service (signed monitoring library) |
| Brightness | WMI `WmiMonitorBrightness`; DDC/CI `GetMonitorBrightness` for external displays |
| Network | IP Helper `GetIfTable2` |
| Ports / processes | `GetExtendedTcpTable` / `GetExtendedUdpTable` + `QueryFullProcessImageName` |
| Packages | `winget upgrade` / `scoop status` CLI JSON |

## M5 TODO Checklist

- [ ] Accept ADR-0005 (pin .NET, Windows App SDK, MSIX-vs-Inno decision).
- [ ] Scaffold the three-component solution + Named Pipes IPC with ACLs restricted to the signed client.
- [ ] SQLite WAL store, rollups, and pruning against `shared/schema/v1.sql` (mirror ADR-003).
- [ ] CSV/JSON exporters passing the `export-v1` golden fixtures.
- [ ] Collectors: CPU/RAM, GPU/NPU, thermals, brightness, network.
- [ ] Port monitor + port-to-project mapping + user-session-scoped safe kill (mirror ADR-0004 rules).
- [ ] `winget` / `scoop` outdated-package checker.
- [ ] Tray agent + dashboard window at macOS feature parity.
- [ ] Active-device heartbeat + Settings opt-out per `analytics-ping-v1.md`.
- [ ] Code signing + installer packaging + auto-updater.
- [ ] Enable the Windows CI job (see `.github/workflows/ci.yml` TODO block).

**Exit criteria (ROADMAP M5):** reads/exports the exact same SQLite/CSV/JSON schemas as macOS; feature parity; passes signing + install verification on Windows 10/11.
