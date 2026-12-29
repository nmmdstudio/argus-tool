# Argus Design System

> **v3 (2026-12-29) — native first.** The custom "Instrument" skin (graphite neutrals, amber
> accent, mono everywhere) read as a designed-for-Dribbble look, not a real app. v3 replaces it:
>
> 1. **Each platform looks exactly like its own first-party apps** (macOS: Activity Monitor,
>    System Settings; Windows: Settings, Task Manager; iOS: Settings, Health; Android: Settings, Files).
>    Use system controls, system materials (Liquid Glass, Mica, M3 surfaces) and **system colours**.
> 2. **Accent = the system accent** (`.tint` / `AccentFillColorDefault` / `colorScheme.primary`
>    / `@accent_color`). No brand accent.
> 3. **Type = the system UI font** with tabular digits. Mono only for ports, PIDs, IPs, hashes, quant names.
> 4. **Metric hues follow Apple's Activity Monitor convention** and the old `DESIGN.md` §1.3 table:
>    CPU blue, memory green, GPU purple, network teal, temperature orange, using system colours
>    (`systemBlue`, `systemGreen`…). Hue appears only in the sparkline/icon, never on the value text.
> 5. **Title Case on macOS/Windows buttons and section headers** where the platform does (macOS HIG);
>    sentence case on Android and Windows body text. Follow the platform, not a house style.
>
> Sections below still apply for **layout, density, component behaviour, copy and the slop
> list**. Where §2.1–2.3 colour/type values conflict with these five rules, these rules win;
> the hex values remain only as fallbacks for the web mockup and GTK. Reference: `mockup.html`.


- Status: v2, 2026-12-29. Supersedes the colour table in `DESIGN.md` §1.3 where they disagree.
- Audience: humans **and coding agents**. Every rule here is checkable. If a rule is ambiguous, follow the stricter reading.
- Companion docs: `TASTE.md` (review checklist for agents), `DESIGN.md` (per-platform material and API rules), `mockup.html` (visual reference).

Argus is an instrument, not a product page. It should feel like a good multimeter or a
well-set terminal: quiet, precise, dense where it needs to be, and confident enough to leave
space empty. The look comes from **type, alignment and restraint**, not from effects.

---

## 1. Direction (five lines)

1. **Who:** developers who keep Argus open all day next to an editor and a terminal.
2. **Feel:** calm graphite instrument panel; numbers are the decoration.
3. **One accent:** a single signal colour (default "Signal Amber"), used only for the thing that needs you now.
4. **Type does the work:** one sans for words, one mono for values. Hierarchy from size and weight, never from colour or boxes.
5. **Never:** gradients, glows, emoji, sparkle badges, coloured icon tiles, uppercase tracked labels, pulsing dots.

---

## 2. Tokens

Tokens are named by **role**. Views never reference a literal. Each platform maps the token
once (see §7). Values below are the reference for the web mockup and for platforms without a
system equivalent.

### 2.1 Colour: surfaces and ink (neutral, slightly warm)

| Token | Light | Dark | Use |
|--|--|--|--|
| `surface.base` | `#F6F5F2` | `#111110` | Window background |
| `surface.raised` | `#FFFFFF` | `#1A1A18` | Panels, popover body |
| `surface.sunken` | `#EEEDE9` | `#0C0C0B` | Code, logs, input wells |
| `line.hairline` | `#E3E1DB` | `#262624` | Dividers, panel borders (1 px, or 0.5 px on 2x) |
| `line.strong` | `#CFCCC4` | `#3A3936` | Focused input, selected row edge |
| `ink.primary` | `#1C1B19` | `#EDECE8` | Values, titles |
| `ink.secondary` | `#5F5D57` | `#A3A19A` | Labels, body |
| `ink.tertiary` | `#8F8C84` | `#6E6C66` | Units, timestamps, axis text |

Neutrals carry 95 % of the UI. Pure black and pure white are not used for text or surfaces.

### 2.2 Colour: signal (use sparingly)

| Token | Light | Dark | Meaning |
|--|--|--|--|
| `signal.accent` | `#B4690E` | `#E0A050` | Selection, focus, the one primary action, "live" |
| `signal.ok` | `#2F7D4F` | `#6CC08A` | Healthy, connected, passed |
| `signal.warn` | `#A86A00` | `#E3B341` | Elevated, aging, needs attention soon |
| `signal.bad` | `#B3362B` | `#F07A6E` | Failing, offline, critical |

Rules:
- **Budget:** at most one `signal.accent` element per panel, and at most ~5 % of any screen in signal colours when the system is healthy. A healthy machine looks almost monochrome.
- **Status is text first.** Every coloured state also has a word (`ok`, `warn`, `down`) or a shape (6 px square dot, not a glowing circle).
- **Series colours** (charts with 2+ lines): `ink.primary` for the main series, `ink.tertiary` dashed for the comparison, `signal.accent` only for the highlighted one. Upload vs download = solid vs dashed, not teal vs indigo. Route LAN vs Tailscale = text tag, not colour.
- The user may change the accent (Amber, Blue `#3A6EA5`/`#7FA7D6`, Green, or "System accent"). Nothing else is themable.

### 2.3 Type

| Token | Size / line | Weight | Font | Use |
|--|--|--|--|--|
| `type.display` | 28 / 32 | 500 | mono | The one hero value on a screen (e.g. tok/s) |
| `type.value` | 20 / 24 | 500 | mono | Metric values in cards |
| `type.title` | 15 / 20 | 600 | sans | Panel titles, window section |
| `type.body` | 13 / 18 | 400 | sans | Default text |
| `type.label` | 12 / 16 | 500 | sans | Field labels, column headers (sentence case) |
| `type.meta` | 11 / 14 | 400 | mono | Units, timestamps, IDs, ports, PIDs |

- Sans: system UI font (SF Pro, Segoe UI Variable, Roboto Flex, Cantarell/Inter). Mono: SF Mono, Cascadia Mono, JetBrains Mono, Adwaita Mono.
- **All numbers use tabular digits.** Units sit after the value in `type.meta` + `ink.tertiary`, separated by a thin space: `42 %`, `81.4 tok/s`, `:3000`.
- Mobile: +2 to every size except `type.meta` (+1). Respect Dynamic Type / sp.
- Max 3 sizes visible in one panel. No ALL CAPS, no letter-spacing on labels.

### 2.4 Space, size, shape

- Base unit **4**. Scale: `4, 8, 12, 16, 24, 32, 48`. Nothing else.
- Panel padding 16 (desktop) / 16 (mobile). Gap between panels 12. Row height 32 desktop, 44 mobile.
- Radius: `r.sm` 4 (inputs, tags), `r.md` 8 (panels, popover), `r.lg` 12 (mobile sheets). Never fully round except toggles and avatars.
- Borders over shadows. One shadow exists: `elev.pop` = `0 8px 24px rgb(0 0 0 / .12)` (dark `.4`), for popovers and menus only.
- Icons: one stroke set (SF Symbols / Fluent / Material Symbols Outlined / Lucide in mockups), 16 px desktop, 20 px mobile, `ink.secondary`. Icons never sit in coloured tiles.

### 2.5 Motion

- Durations: `80 ms` (hover, press), `160 ms` (expand, cross-fade), `240 ms` (sheet). Ease: standard ease-out.
- Live values update in place, no counting animation. Charts scroll at sample rate.
- Nothing loops, pulses or breathes. "Live" is shown by a static accent dot + the timestamp `2 s ago`.

---

## 3. Layout patterns

### 3.1 Desktop main window (1200 × 800)
- Left sidebar 200 px: plain text list with 16 px icons, grouped: **Machine** (Overview, Processes, Ports, Containers & VMs, Storage) · **AI** (Local AI, Usage) · **Fleet** (Devices, Tailscale) · **Me** (Weekly, Alerts, Settings).
- Content: a 12-column grid with 12 px gutters. Top row is always the **status line**: host name, route, uptime, last sample time. No hero banners.
- Tables are first-class: left-aligned text, right-aligned numbers, hairline rows, no zebra stripes.

### 3.2 Menu-bar / tray popover (360 × 560)
- Header: host + status word. Then a 2×3 grid of values (CPU, Mem, GPU, Net, Temp, tok/s). Then "Needs attention" (max 3 rows). Then "Listening" ports (max 5). Footer: Open dashboard, Settings.
- If nothing needs attention, the section says `Nothing needs you.` in `ink.tertiary` and takes one line.

### 3.3 Mobile companion (iOS / Android)
- Tab bar: **Fleet**, **AI**, **Alerts**, **Settings**. Device detail is a pushed screen, not a tab.
- Fleet list rows: name, platform glyph, route tag, one key value (CPU or tok/s), status square.
- Glass/Material chrome stays native (see `DESIGN.md`); content follows these tokens.

---

## 4. Components

Each component lists **anatomy → states → don'ts**.

| Component | Anatomy | States | Don't |
|--|--|--|--|
| **Metric** | label (`type.label`, secondary) · value (`type.value`) · unit (`type.meta`) · optional 60 s sparkline (1 px, `ink.tertiary`) | normal, warn (value turns `signal.warn` + word), bad | No icon in a tile, no progress ring, no % change badge unless asked |
| **Panel** | title row (title + optional right-aligned meta/action) · body | default, empty, loading (skeleton lines, no shimmer), error (one sentence + retry) | No nested panels, no shadow, no coloured header |
| **Table row** | text left, numbers right, actions revealed on hover/focus at the far right | hover (`surface.sunken`), selected (2 px `signal.accent` left edge) | No zebra, no row icons unless they carry info |
| **Status** | 6 px square + word | ok / warn / down / unknown (hollow square) | No glow, no pulse, no colour-only |
| **Tag** | `type.meta`, 1 px `line.hairline` border, `r.sm` | neutral only | No filled coloured pills |
| **Button** | primary (filled `ink.primary` on light / `ink.primary` text on `surface.raised` dark), secondary (hairline border), quiet (text) | hover, press, focus ring 2 px `signal.accent`, disabled | One primary per view. No gradient, no icon-only primary |
| **Destructive action** | quiet button in `signal.bad` text → confirm inline ("Stop node (pid 4121)? Stop / Cancel") | | No modal for single-process actions; never auto-confirm |
| **Chart** | hairline axes, 3 y-ticks max, `type.meta` labels, crosshair on hover with exact value | | No area gradients, no 3D, no legend if ≤2 series (label lines directly) |
| **Empty state** | one sentence what this is + one action | | No illustration, no "Oops", no emoji |
| **Command palette** (`⌘K` / `Ctrl K`) | input + grouped results + key hints | | — |

---

## 5. Copy

- Sentence case everywhere. Verbs on buttons: `Stop`, `Open`, `Copy SSH`, `Run test`.
- State facts, not feelings: `Disk full in ~9 days` not `Uh oh, running low!`.
- Numbers over adjectives: `81 tok/s` not `Blazing fast`.
- No marketing words in the app (`seamless`, `powerful`, `supercharge`, `AI-powered`).
- Times are relative under 1 h (`12 s ago`, `4 min ago`), absolute after.

---

## 6. Data density levels

Users pick **Calm** (default) or **Dense** in Settings. Dense reduces row height to 24, panel
padding to 12, and shows extra columns. Never change type sizes between modes.

---

## 7. Platform mapping

| Token | SwiftUI | WinUI 3 | Compose | GTK / Kirigami |
|--|--|--|--|--|
| `surface.*` | `ArgusTheme.surface*` asset colours (Any/Dark/HC) | `ArgusSurface*Brush` in `Themes/Argus.xaml` | `ArgusColors.surface*` in `ArgusTheme.kt` | `@define-color argus_surface_*` in `style.css` / `Kirigami.Theme` overrides |
| `ink.*` | `.primary/.secondary/.tertiary` foreground styles | `TextFillColor*Brush` | `onSurface`, `onSurfaceVariant`, custom tertiary | `@view_fg_color`, `.dim-label` |
| `signal.accent` | `ArgusTheme.accent` (or `.tint` if "System accent") | `ArgusAccentBrush` / `AccentFillColorDefaultBrush` | `ArgusColors.accent` | `@accent_color` override |
| `signal.ok/warn/bad` | asset colours | `SystemFillColor{Success,Caution,Critical}Brush` | extended colours | `@success_color`, `@warning_color`, `@error_color` |
| mono | `.monospaced()` + `.monospacedDigit()` | `Cascadia Mono` + `NumeralAlignment=Tabular` | `FontFamily.Monospace` + `tnum` | `.monospace`, `.numeric` |

Each platform must have exactly **one** theme file that defines these. A view that contains a
hex literal, a raw font size, or a padding not on the scale fails review.

---

## 8. Feature-to-screen map

| Screen | Panels |
|--|--|
| Overview | Status line · 6 metrics · Needs attention · Listening ports · Local AI summary · Fleet strip |
| Local AI | Engine list (Ollama, llama.cpp, LM Studio, MLX, vLLM) · live decode/prefill tok/s, TTFT · resident models + memory · bottleneck line · speed test · load/unload |
| Usage | Coding agent tokens/cost by day & project (Claude Code, Codex, Cursor, Gemini CLI) · quota windows · local vs cloud tokens |
| Containers & VMs | Docker/OrbStack/Podman containers · VMs (UTM, Parallels, Lima/Colima, Multipass, WSL2, Proxmox) · logs drawer |
| Ports | Port · process · project · branch · uptime · Stop |
| Storage | Volumes, SMART/wear, reclaimable dev caches (DerivedData, node_modules, Docker, Gradle, simulators) |
| Workstation | Toolchain versions & drift · git repos with unpushed work · dev certs/profiles expiry · build timings · backups age |
| Devices / Tailscale | Tailnet peers: online, direct vs DERP, latency, key expiry, exit node · actions: Copy SSH, Wake, Screen Share |
| Weekly | Opt-in weekly digest (see `ROADMAP.md` §Retention) |
