# ADR-0005: Windows Stack

- Status: Proposed — TODO: accept during M0; revisit before M5 kickoff
- Date: TODO
- References: `ROADMAP.md` §1.3 & §2 (ADR-005), `ARCHITECTURE.md` §4

## Context

macOS is committed to Swift. Windows needs native tray support, hardware counters (PDH/DXGI/IP Helper), a privileged Windows Service, and a signed installer — while implementing the exact contracts in `shared/` (SQLite schema, export spec, sync protocol). Options considered: (a) C#/.NET + WinUI 3, (b) Rust core + native Win32 shell, (c) cross-platform UI toolkit.

## Decision (proposed)

Commit to **C# / .NET 9 + WinUI 3 (Windows App SDK)**:

- `Argus.Core` — class library implementing the `shared/` contracts with `Microsoft.Data.Sqlite`.
- `Argus.App` — WinUI 3 dashboard + tray agent.
- `Argus.SensorService` — privileged Windows Service over ACL-restricted Named Pipes.
- Packaging: MSIX or Inno Setup; auto-update via Velopack.

**Rejected alternatives:**

- *Rust + Win32 shell:* first-class interop but adds an FFI boundary and a second systems language for no contract benefit — the shared contracts are data formats, not shared code.
- *Cross-platform toolkit (Flutter/Electron):* breaks the native-first principle and complicates privileged sensor access and process management.

## Consequences

**Positive:** one language for the whole Windows side; mature PDH/DXGI/WMI/Named Pipes interop; data contracts stay identical to macOS.

**Negative / risks:**

- TODO: WinUI 3 tray support still needs Win32 interop — spike in M5.
- TODO: pin .NET + Windows App SDK versions and record them here.
- TODO: MSIX vs Inno Setup decision (MSIX service support vs. update freedom).

## Open TODOs before acceptance

- [ ] Confirm `Microsoft.Data.Sqlite` supports the WAL/pragma profile from ADR-0003.
- [ ] Decide MSIX vs Inno Setup with auto-updater (Velopack) implications.
- [ ] Verify NPU counters (DirectML / Compute) on target Copilot+ hardware.
