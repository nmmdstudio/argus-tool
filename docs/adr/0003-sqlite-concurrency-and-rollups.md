# ADR-0003: SQLite Concurrency & Downsampling

- Status: Proposed — TODO: accept during M0; validate during M1 store work
- Date: TODO
- References: `ROADMAP.md` §2 (ADR-003), `ARCHITECTURE.md` §5, `shared/schema/v1.sql`

## Context

Telemetry arrives at a 1–2s cadence forever, while the UI reads concurrently (live sparklines, dashboard charts, exports) and multi-device viewers may query history. A naive design — one write transaction per sample on the main thread — stalls the UI, hammers the SSD, and grows the database without bound. Both platforms must share the exact same storage behavior because they share `v1.sql`.

## Decision (proposed)

- **Single writer actor** in the core engine (GRDB on macOS, `Microsoft.Data.Sqlite` on Windows); the UI only ever reads.
- SQLite **WAL mode** with `busy_timeout = 5000`, `synchronous = NORMAL`.
- Samples accumulate in an **in-memory ring buffer** and flush as one batched insert transaction every **5–10s**.
- **Rollups 1s → 1m → 15m** (min/avg/max per `v1.sql`) run on a low-priority background timer; 15m buckets compute from 1m buckets, not raw rows.
- **Pruning** (raw 24h, rollups 30d+) runs on the same low-priority timer in interruptible batches.

## Consequences

**Positive:** UI never blocks on writes; SSD write amplification is bounded; database size is predictable; semantics are identical across platforms.

**Negative / risks:**

- Up to ~10s of samples can be lost on a crash — acceptable for monitoring data.
- TODO: size the ring buffer against the < 50 MB total memory budget.
- TODO: define the post-sleep/wake rollup catch-up rule (compute from surviving raw rows vs. skip the gap).

## Open TODOs before acceptance

- [ ] Confirm the GRDB single-writer actor compiles clean under Swift 6 strict concurrency.
- [ ] Define the batch-insert API in `ArgusCore` and mirror it exactly in `Argus.Core` (M5).
- [ ] Decide the space-recovery strategy (`auto_vacuum` vs scheduled VACUUM — see pruning TODO in `v1.sql`).
