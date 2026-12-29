# Instructions for coding agents

Read this before changing anything in this repo.

## Source of truth (in priority order)

1. `docs/design/SYSTEM.md` — design system, **v3 native-first** (the top block overrides the rest).
2. `docs/design/TASTE.md` — taste rules, slop list and the PR checklist. Run it on every UI change.
3. `docs/design/DESIGN.md` — per-platform material and API rules (Liquid Glass, Mica, M3, libadwaita).
4. `docs/design/mockup.html` — visual reference for every screen on macOS, Windows, iOS, Android.
   Open with `?p=mac|win|ios|and&m=light|dark`. It is a reference, not production code; do not port its CSS.
5. `ARCHITECTURE.md` §10–11 — Phase 6 module interface (`localai`, `usage`, `containers`, `vms`,
   `tailnet`, `workstation`, `storage`, `digest`) and UI architecture.
6. `ROADMAP.md` (milestone order + exit criteria) and `TODO.md` (checkboxes). Keep both in sync when you finish work.

## UI rules in short

- Use native controls, system materials, the **system accent**, the system font with tabular digits.
- Monospace only for ports, PIDs, IPs, hashes, quant names.
- Metric hues (CPU blue, memory green, GPU purple, network teal, temperature orange) via system colours, on sparklines/icons only.
- One theme file per platform; no hex literals, raw font sizes, or off-scale spacing in views.
- No gradients, glows, emoji, sparkle badges, pulsing dots, cards-in-cards, custom-drawn controls.
- Every UI PR: paste the `TASTE.md` checklist and attach light + dark screenshots.

## Product rules

- Offline-first; usage data never leaves the device unless the user opts in.
- Retention features must follow the Do/Never table in `ROADMAP.md` Milestone 12 (no streaks, badges or re-engagement pushes).
- Destructive actions confirm inline, name the target, and are never available remotely for VMs and storage.

## Next up

Milestone 8 (UI v2): implement the v3 tokens as one theme file per platform, starting with macOS + iOS, matching `mockup.html`.
