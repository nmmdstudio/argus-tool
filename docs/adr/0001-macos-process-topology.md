# ADR-0001: macOS Process Topology

- Status: Proposed — TODO: accept or revise during M0
- Date: TODO
- References: `ROADMAP.md` §2 (ADR-001), `ARCHITECTURE.md` §3

## Context

`ARCHITECTURE.md` lists three macOS components: Main Dashboard App, Menu-Bar Agent, and Privileged Helper Daemon. Running the dashboard and the menu-bar agent as two separate resident processes doubles idle RAM, adds an XPC hop between them, and creates a second SQLite writer — the exact costs the native-first, least-privilege principles tell us to avoid. Only genuinely privileged sensor reads justify a separate process.

## Decision (proposed)

Ship a **single `Argus.app` binary** containing both the dashboard window and the menu-bar agent:

- Toggle `NSApp.activationPolicy` at runtime: `.accessory` when the dashboard is closed (menu-bar-only), `.regular` when it is open.
- Keep only the **privileged sensor daemon** as a separate process, installed on demand via `SMAppService`.
- The single SQLite writer lives in this one app process (aligns with ADR-0003).

## Consequences

**Positive:** roughly halves idle RAM; eliminates an app↔agent IPC hop; exactly one SQLite writer; one Sparkle update path; simpler XcodeGen target graph.

**Negative / risks:**

- A crash of the single process takes down both tray and dashboard — TODO: evaluate whether that is tolerable (mitigation: Sparkle + relaunch on next login).
- TODO: verify the `.accessory ↔ .regular` activation toggle doesn't glitch menu-bar visibility across supported macOS versions.

## Open TODOs before acceptance

- [ ] Confirm SwiftUI window + AppKit `NSStatusItem` coexist cleanly in one process with the activation-policy toggle (M2 spike).
- [ ] Confirm dock icon show/hide behavior on toggle is acceptable UX.
- [ ] Reflect the single-target plan in `macos/project.yml` when it lands (M2).
