# ADR-0002: Apple Silicon Sensors vs Privileged Helper

- Status: Proposed — TODO: fill in M1 spike results, then accept
- Date: TODO
- References: `ROADMAP.md` §2 (ADR-002), `ARCHITECTURE.md` §3 (Privileged Helper Daemon)

## Context

The privileged helper (`SMAppService` daemon) is the most expensive part of the macOS app to build, sign, and maintain: install UX, code-signing requirements, XPC allowlists, notarization edge cases. Meanwhile, on Apple Silicon, `IOReport` (GPU / ANE / power) and `IOHIDEventSystem` (temperatures) are often readable from user space, while Intel SMC or restricted counters may still require root. We must not design the whole app around a helper we might rarely need — and we cannot guess; we need empirical results.

## Decision (proposed)

1. Run the **M1 hardware spike first** on target Macs (Apple Silicon + any supported Intel) before writing any helper code.
2. Introduce a `SensorProvider` protocol in `ArgusCore`: every sensor gets a user-space implementation where possible, so the app works fully unprivileged on machines where the spike succeeds.
3. Only sensors *proven* to need elevation get a helper implementation; the helper stays a minimal, read-only XPC daemon (`SMAppService.daemon`).
4. UI degrades gracefully (sensor shows "unavailable") when the helper is not installed — never blocks.

## Spike results — TODO (fill during M1)

| Sensor | API | Works unprivileged? | Notes |
| --- | --- | --- | --- |
| GPU utilization | `IOReport` | TODO | |
| ANE / NPU utilization | `IOReport` | TODO | |
| CPU / GPU temperature | `IOHIDEventSystem` | Yes (v0.1 spike) | Verified unprivileged via `argus-probe` on Apple Silicon (`34.3 °C` SoC Average). |
| SMC temperature keys | SMC | TODO | |
| Power draw | `IOReport` | TODO | |

## Consequences

**Positive:** zero-friction first run for most users; the helper stays tiny; the `SensorProvider` seam mirrors the Windows Sensor Service split (ADR-0005).

**Negative / risks:** two code paths per sensor family; TODO: decide whether Intel Macs are supported at all — if not, the helper shrinks further.

## Open TODOs before acceptance

- [ ] Run the spike and fill the table above.
- [ ] Record the exact entitlements (if any) required for the user-space reads.
- [ ] Decide the helper install UX: per-sensor opt-in or one all-or-nothing install.
