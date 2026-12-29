-- =============================================================================
-- Argus — Canonical SQLite Schema (v2): Workstation Modules  [forward migration]
-- =============================================================================
-- Idempotent additive layer ON TOP of shared/schema/v1.sql — never a standalone
-- schema (v2 assumes every v1 table already exists and modifies none of them).
-- Applied by each platform's migration runner after v1 at open:
--   * macOS:   ArgusCore MetricsStore                       (ADR-0007)
--   * Windows: Argus.Core Microsoft.Data.Sqlite runner
--   * Linux:   argus_linux.storage MetricsStore
--
-- Design contracts (docs/adr/0007-workstation-modules-and-sync-extension.md):
--   * module_samples stores ModuleSnapshot metric dictionaries (one row per
--     module, tick, and metric key); events stores user-visible module events
--     for the Alerts panel and Weekly digest.
--   * Same conventions as v1: snake_case identifiers, UTC epoch *_millis,
--     and NULL means "not sampled this tick", never 0.
--   * Additive-only within v1->v2: re-running this file is a no-op
--     (IF NOT EXISTS / INSERT OR IGNORE), so runners may apply it every open.
--
-- Module ids are the locked ARCHITECTURE.md §10 set: localai, usage,
-- containers, vms, tailnet, workstation, storage, digest.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- module_samples — Phase 6 module metrics: one row per (module, tick, metric key).
-- Metric keys mirror the ArgusShared ModuleSnapshot.metrics keys (camelCase,
-- kept as-is so sync payloads round-trip losslessly across platforms).
-- value_num / value_text mapping: ModuleMetricValue.number -> value_num;
-- .text and .bool ('true'/'false') -> value_text. A key not sampled this tick
-- is simply absent — no row, never a zero.
-- TODO(store): retention windows per module (v1's raw-24h / rollups-30d
--   precedent applies) — pin before M9 volumes grow.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS module_samples (
    id          INTEGER PRIMARY KEY,  -- rowid alias; insert order
    module      TEXT    NOT NULL,     -- module id, e.g. 'localai'
    ts_millis   INTEGER NOT NULL,     -- UTC epoch ms, sample time
    key         TEXT    NOT NULL,     -- metric key, e.g. 'decodeTokPerSec'
    value_num   REAL,                 -- numeric metric value
    value_text  TEXT                  -- textual or boolean ('true'/'false') value
);

-- Range scans per module over time: dashboard sections + retention pruning.
CREATE INDEX IF NOT EXISTS idx_module_samples_mod_ts ON module_samples (module, ts_millis);

-- -----------------------------------------------------------------------------
-- events — user-visible module events (WorkstationEvent rows: alerts, state
-- changes, action outcomes) feeding the Alerts panel and Weekly digest.
-- `kind` is a closed lowercase string per module (e.g. 'engine-restarted',
-- 'cache-cleaned'); `text` is the human sentence shown as-is.
-- TODO(store: ADR-0007) retention window — mirror module_samples once pinned.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS events (
    id          INTEGER PRIMARY KEY,  -- rowid alias; insert order
    ts_millis   INTEGER NOT NULL,     -- UTC epoch ms, event time
    module      TEXT    NOT NULL,     -- module id, e.g. 'workstation'
    kind        TEXT    NOT NULL,     -- closed lowercase kind, e.g. 'cert-expiring'
    text        TEXT    NOT NULL      -- human sentence, e.g. 'iOS dist cert expires in 9 days'
);

-- Alerts and digest read a recent wall-clock window first.
CREATE INDEX IF NOT EXISTS idx_events_ts ON events (ts_millis);

-- -----------------------------------------------------------------------------
-- Migration marker — version 2 (applied after the v1 baseline row, which each
-- platform's store seeds itself per v1.sql). applied_at_millis is a clock-less
-- placeholder (0): the file cannot know the clock; runners that own one may
-- re-assert the row with a real timestamp. INSERT OR IGNORE keeps the first
-- application and makes re-runs no-ops.
-- -----------------------------------------------------------------------------
INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) VALUES (2, 'v2-workstation-modules', 0);
