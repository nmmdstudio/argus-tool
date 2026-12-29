# ADR-0007: Workstation Modules & Sync Extension

- Status: Accepted
- Date: 2026-12-29
- References: `ARCHITECTURE.md` §10 (module interface) & §7 (safety), `AGENTS.md` (product rules), `ROADMAP.md` Phase 6 (M9–M11), `shared/specs/sync-protocol-v1.md` §6.1, `shared/schema/v2.sql`, ADR-0002 (privilege precedent), ADR-0003 (SQLite contracts this migration extends)

## Context

Phase 6 adds eight workstation modules — `localai`, `usage`, `containers`, `vms`, `tailnet`, `workstation`, `storage`, `digest` (`ARCHITECTURE.md` §10) — across four native stacks (Swift, .NET, Python, Kotlin). Without one contract each platform drifts on sampling, availability, and action safety, and the UI grows per-module special cases. Host Mode also needs to carry module data to paired viewers, and eventually remote actions, without weakening sync-v1's read-only-by-default posture. These decisions are locked before M9 so the UI stays generic and every platform implements the same seam.

## Decision

1. **One module contract.** `WorkstationModule` (ArgusCore; mirrored per platform) exposes `id` (locked §10 set), `displayName`, `sampleInterval: Duration`, `actions: [ModuleActionDescriptor]` — each declaring risk `read | local-write | destructive` — `availability() -> available | notInstalled | needsPermission(String)`, and `sample() async throws -> ModuleSnapshot` (camelCase metric keys mapped to typed `number | text | bool` values). The `ModuleRegistry` actor is the single seam the collector bus and sync server sample through: it samples available modules only and swallows individual errors, so one failing module never stops the others. UI sections render generically from `ModuleSnapshot` + `WorkstationEvent`; per-module samples and events persist via `shared/schema/v2.sql` (`module_samples`, `events`).
2. **User space by default.** Modules run in the agent's user context; no new privileges. Anything needing root reuses the existing read-only helper with a new read-only method, reviewed through a separate ADR (ADR-0002 precedent).
3. **Remote action safety.** Module actions over sync follow the declared risk: `read` is allowed on both `ro` and `rw` pairings; `local-write` and `destructive` require `.rw`; and `destructive` actions are **never** available remotely for `vms` and `storage`, regardless of pairing (AGENTS.md product rule). Destructive actions confirm inline and name the target. `RemoteActionPolicy.isAllowedRemotely` encodes the rule so every platform and the host server enforce it identically.
4. **Privacy.** `usage` logs never leave the device unless the user opts in ("Share usage with my devices"). The host strips the `usage` module at the seam (`ModuleRegistry.filterForSync`) before any frame is encoded — un-opted usage data never reaches the wire.
5. **Additive sync extension.** Hosts may add a `modules` object inside `snapshot` frames (sync-protocol-v1.md §6.1): keys are module ids, values mirror `ModuleSnapshot` wire keys. Old viewers ignore unknown keys, so v1 stays valid — no version bump, no negotiation. Viewers degrade gracefully: missing `modules` means no module data; unknown module ids or metric keys render nothing.
6. **Storage.** `shared/schema/v2.sql` is an idempotent, additive-only forward migration layered on `v1.sql`: two new tables (`module_samples`, `events`), their indexes, and the version-2 migration row. It modifies no v1 table, and runners may re-apply it on every open (`IF NOT EXISTS` / `INSERT OR IGNORE`).

## Consequences

**Positive:** one seam for all platforms and a generic UI that new modules plug into without UI-type changes; the registry actor makes sampling data-race-safe under Swift 6 checking; the `modules` payload is additive, so already-paired viewers keep working unmodified; `v2.sql` layers onto any v1 database with zero migration-window risk.

**Negative / risks:**

- The wire extension ships before every platform renders it — harmless (additive), but module ids and risk strings are now cross-platform contract surface and must not drift.
- The registry samples modules sequentially; a slow `sample()` delays the bus for everyone. Modules must keep samples cheap; parallel sampling can land later inside the registry without a contract change.
- `module_samples`/`events` have no retention policy yet; M9 must pin windows before volumes grow (v1's raw-24h / rollups-30d precedent applies).

## Open TODOs

- [ ] Per-module `module_samples` / `events` retention windows (with M9).
- [ ] Action frames (`action_request` / `action_result`) — additive v1 frames with host-side `RemoteActionPolicy` enforcement; design with M10's container/VM actions.
- [ ] Fine-grained per-module remote grants beyond `ro`/`rw` — deliberately out of scope unless users ask.
