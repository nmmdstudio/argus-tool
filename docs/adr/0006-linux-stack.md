# ADR-0006: Linux Stack

- Status: Accepted
- Date: 2026-12-28
- References: `ROADMAP.md` (Phase 3 expansion), `docs/design/DESIGN.md` §5 (Linux UI), `shared/schema/v1.sql`, `shared/specs/*` contracts, ADR-0003 (SQLite concurrency), ADR-0005 (Windows stack — sibling decision)

## Context

Argus's macOS app is Swift (ADR-0001) and the Windows app is .NET + WinUI 3 (ADR-0005); both implement the same `shared/` contracts (`v1.sql`, export/sync/analytics specs). Phase 3 adds Linux desktops — **Arch Linux and Debian/Ubuntu** are the targets. Neither existing stack is viable there, and the candidates each clash with Argus's principles:

- *Electron / Tauri:* violates native-first; 100+ MB runtime for a menu-bar-class tool.
- *Rust + gtk4-rs / Qt:* introduces a third systems language and toolchain for zero contract benefit — the contracts are data formats, not shared code.
- *C# / .NET on Linux:* a second heavyweight runtime to ship, sign, and keep patched; ADR-0005 already showed the GTK binding story is second-class.

What Arch and Debian *do* ship first-class in their own repositories: Python 3.11+, `gtk4`, `libadwaita`, `python-gobject`, and OpenSSL. The GNOME-first UI is already specified in `docs/design/DESIGN.md` §5.1 as `AdwNavigationSplitView` + libadwaita named colours — PyGObject reaches all of it.

## Decision

Build **Argus Linux** as a pure-native Python application:

1. **Python 3.9+ compatible core** (`from __future__ import annotations` everywhere): `/usr/bin/python3` on the macOS dev host is 3.9.6, while Arch/Debian ship 3.11+, so the core, CLI, sync server, and tests run on any of them — and on any POSIX dev host.
2. **UI: GTK4 + libadwaita via PyGObject** (`Adw.Application`, `AdwNavigationSplitView` with the Overview / Hardware / Ports / Updates / Remote-Host / Settings sidebar of DESIGN.md §5.1, system accent + dark preference, no custom theme). PyGObject stays an *optional* `[gui]` extra — everything else is importable without it. Tray is a **StatusNotifierItem** (KDE Plasma; stock GNOME shows no tray without an extension, which matches DESIGN.md §5.1's "tray is a bonus").
3. **Storage: stdlib `sqlite3`** in WAL mode against the exact `shared/schema/v1.sql` schema (same pragmas, rollups, retention, and `availability_mask` bits as ADR-0003 / the Swift `MetricsStore`).
4. **Sync server: stdlib `asyncio` + `ssl`** serving `wss://<host>:48291/argus/v1` with a pure stdlib RFC 6455 WebSocket implementation; RSA 2048 self-signed identity generated via `/usr/bin/openssl`, SHA-256 DER fingerprint pinned at pairing, 32-byte base64url bearer token at `0600`.
5. **Collectors: native `/proc` and `/sys` only** (`/proc/stat`, `/proc/meminfo`, `/proc/net/dev`, `/proc/net/tcp{,6}` + `udp{,6}`, `/sys/class/hwmon`, `backlight`, `drm/*/gpu_busy_percent`) — no `ps`/`lsof`/` sensors` subprocesses.
6. **Packaging: native distro packages** — Arch `PKGBUILD` (`.pkg.tar.zst`) and Debian/Ubuntu `.deb`; no Flatpak/AppImage for v1 (TODO: revisit after first release).
7. **Zero mandatory third-party pip dependencies** for core/CLI/server/tests. **Pure-native strategy:** no Rust/Go/.NET runtime, tiny RAM/disk footprint, and 100% unit-testable via injectable `proc_root`/`sys_root` fixtures on any POSIX host — including the macOS dev machine.

## Consequences

**Positive:** one language for the whole Linux side with distro-managed GUI deps; the `linux/argus_linux` package mirrors the Swift `ArgusShared`/`ArgusCore` JSON schema exactly (same keys, values, and timestamps), so macOS/iOS viewers pair with Linux hosts unchanged; every parser and SQL path is covered by stdlib `unittest` suites runnable anywhere; distribution is two `makepkg`/`dpkg` commands.

**Negative / risks:**

- Python's RAM floor (~30–50 MB) exceeds a compiled menu-bar agent — acceptable for a full dashboard app; keep the headless host-mode service lean.
- PyGObject quality varies by distro packaging; mitigated by keeping GUI code thin and optional, with collectors/storage/sync entirely UI-free.
- No type-checking safety net like Swift's — mitigated with dataclass models that match the Swift schema and contract tests pinning exact JSON.
- `/proc`/`/sys` parsing is kernel-version-sensitive; mitigated by never-crash collectors and fixture tests that document each parser's expected format.

## Open TODOs

- [ ] Finalize app id / domain (`dev.argus.Argus` placeholder) and icon set.
- [ ] Harden the `.deb` (dpkg triggers, icon cache) and sign the Arch package.
- [ ] Flatpak/AppImage decision after the first native packages ship.
- [ ] Battery, per-core CPU, and NVIDIA/Intel GPU collectors (currently AMD `gpu_busy_percent` only) — add via the same injectable `sys_root` seam.
