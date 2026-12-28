-- =============================================================================
-- Argus — Canonical SQLite Schema (v1)  [SKELETON]
-- =============================================================================
-- Single source of truth for the local telemetry database, implemented by BOTH
-- platforms against this exact file:
--   * macOS:   macos/Packages/ArgusCore  (SQLite3 C API — zero external
--                                    dependencies)              — Milestone M1
--   * Windows: windows/Argus.Core        (Microsoft.Data.Sqlite) — Milestone M5
--
-- Design contracts (see docs/adr/0003-sqlite-concurrency-and-rollups.md):
--   * WAL mode, single writer actor per host process.
--   * Raw 1–2s samples buffered in an in-memory ring buffer, batch-inserted
--     every 5–10s in one transaction.
--   * Rollups 1s -> 1m -> 15m (min/avg/max) on a low-priority background timer.
--   * Retention enforced by a pruning job (not triggers): raw 24h, rollups 30d+.
--
-- Every client connection MUST apply at open:
--   PRAGMA journal_mode = WAL;   -- persistent in the DB file, but re-assert
--   PRAGMA busy_timeout = 5000;
--   PRAGMA synchronous = NORMAL;
--
-- Conventions:
--   * snake_case identifiers; timestamps are UTC epoch *_millis.
--   * TODO(schema): confirm millisecond granularity (vs seconds) before M1 —
--     ms avoids bucket collisions in rollups; s halves index size.
--   * NULL means "not sampled this tick" and never means 0.
--
-- Marker legend: TODO(schema) = resolve while finalizing v1 (M0/M1)
--               TODO(store)  = resolve while implementing the storage layer (M1)
-- =============================================================================

-- -----------------------------------------------------------------------------
-- schema_migrations — applied by each platform's migration runner
--   macOS: ArgusCore MetricsStore seeds the baseline row on first open |
--   Windows: TODO(store) tiny runner in Argus.Core
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS schema_migrations (
    version           INTEGER PRIMARY KEY,   -- monotonically increasing
    name              TEXT    NOT NULL,     -- human-readable, e.g. 'v1-baseline'
    applied_at_millis INTEGER NOT NULL
);

-- Baseline row, seeded on first open (ArgusCore MetricsStore):
--   INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis)
--   VALUES (1, 'v1-baseline', <now_ms>);
-- TODO(schema): define migration policy — additive-only within v1; destructive
--   changes require a new versioned file (v2.sql), never edits to this one.

-- -----------------------------------------------------------------------------
-- raw_samples — high-resolution tier: 1–2s cadence, 24h retention.
-- One wide row per tick. Domains that did not report this tick stay NULL and
-- are flagged in availability_mask (bit assignments below).
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS raw_samples (
    id                INTEGER PRIMARY KEY,  -- rowid alias; insert order
    ts_millis         INTEGER NOT NULL,     -- UTC epoch ms, sample time

    -- CPU ---------------------------------------------------------------------
    cpu_total_pct     REAL,                 -- 0.0–100.0 across all logical cores
    cpu_user_pct      REAL,
    cpu_system_pct    REAL,
    load_avg_1m       REAL,                 -- TODO(schema): no direct Windows
                                             -- equivalent — NULL or synthetic?

    -- RAM -----------------------------------------------------------------------
    mem_total_bytes     INTEGER NOT NULL,   -- constant per boot; kept per-row
                                             -- so exports are self-contained
    mem_used_bytes      INTEGER,
    mem_available_bytes INTEGER,
    swap_used_bytes     INTEGER,
    mem_pressure_pct    REAL,               -- TODO(schema): pick ONE definition
                                             -- unifying macOS memory-pressure vs
                                             -- Windows commit-charge; document
                                             -- it in shared/specs/export-v1.md.

    -- GPU -------------------------------------------------------------------------
    gpu_util_pct      REAL,                 -- 0.0–100.0
    -- TODO(schema): multi-GPU hosts (Windows iGPU + dGPU): aggregate here plus a
    --   per-device detail table, or one row per device? Decide before M5.
    -- TODO(schema): Apple unified memory — is a gpu_mem_used_bytes column
    --   meaningful at all? If kept for Windows only, document the asymmetry.

    -- NPU ---------------------------------------------------------------------------
    npu_util_pct      REAL,                 -- Apple ANE / Windows NPU counters;
                                             -- NULL when hardware unsupported
    npu_power_mw      INTEGER,              -- TODO(schema): keep only if the
                                             -- ADR-0002 M1 spike shows both
                                             -- platforms can supply it.

    -- Thermals ------------------------------------------------------------------------
    cpu_temp_c        REAL,                 -- CPU/package die temp, degrees C
    gpu_temp_c        REAL,
    thermal_state     TEXT,                 -- 'nominal'|'warning'|'critical' —
                                             -- mirrors MemoryMetrics.Pressure so
                                             -- the enum round-trips losslessly
                                             -- through raw_samples; a distinct
                                             -- thermal-pressure enum lands with
                                             -- the per-zone sensor detail table.
    -- TODO(schema): fan rpm columns? per-zone temp detail table? Decide after
    --   the M1 spike shows what is reliably readable unprivileged.

    -- Brightness --------------------------------------------------------------------------
    brightness_pct    REAL,                 -- built-in display, 0.0–100.0
    -- TODO(schema): multi-display strategy — average, worst-case, or a
    --   display_samples detail table keyed by display_id?

    -- Network -------------------------------------------------------------------------------
    net_rx_bytes_sec  REAL,                 -- aggregate over active interfaces
    net_tx_bytes_sec  REAL,
    -- TODO(schema): does v1 need per-interface detail (Wi-Fi vs Ethernet), or
    --   is aggregate-only enough for charts + exports? Detail => separate table.

    -- Provenance -------------------------------------------------------------------------------
    availability_mask INTEGER NOT NULL DEFAULT 0
    -- Bitfield: bit set = domain reported this tick. Single source of truth for
    -- "sensor missing" vs "legitimately NULL value".
    -- Bit assignments (locked; matches ArgusCore MetricsStore):
    --   0=cpu  1=ram  2=gpu  3=npu  4=thermals  5=brightness  6=network
);

-- -----------------------------------------------------------------------------
-- rollup_1m — 1-minute aggregates (min/avg/max), 30+ day retention.
-- bucket_start_millis = floor(ts_millis / 60000) * 60000 (UTC-aligned).
-- Column rule: rollup names = raw column names + _min/_avg/_max.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS rollup_1m (
    bucket_start_millis INTEGER PRIMARY KEY,
    sample_count        INTEGER NOT NULL,   -- raw rows contributing to bucket

    cpu_total_pct_min   REAL, cpu_total_pct_avg   REAL, cpu_total_pct_max   REAL,
    mem_used_bytes_min  INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
    gpu_util_pct_min    REAL, gpu_util_pct_avg    REAL, gpu_util_pct_max    REAL,
    npu_util_pct_min    REAL, npu_util_pct_avg    REAL, npu_util_pct_max    REAL,
    cpu_temp_c_min      REAL, cpu_temp_c_avg      REAL, cpu_temp_c_max      REAL,
    net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
    net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
    -- TODO(schema): add the remaining triplets to mirror raw_samples coverage:
    --   gpu_temp_c, brightness_pct, mem_pressure_pct, swap_used_bytes.
);

-- -----------------------------------------------------------------------------
-- rollup_15m — 15-minute aggregates, 30+ day retention.
-- bucket_start_millis = floor(ts_millis / 900000) * 900000.
-- Computed FROM rollup_1m (not raw) so aggregation stays cheap.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS rollup_15m (
    bucket_start_millis INTEGER PRIMARY KEY,
    sample_count        INTEGER NOT NULL,   -- number of 1m buckets rolled up (SUM)

    cpu_total_pct_min   REAL, cpu_total_pct_avg   REAL, cpu_total_pct_max   REAL,
    mem_used_bytes_min  INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
    gpu_util_pct_min    REAL, gpu_util_pct_avg    REAL, gpu_util_pct_max    REAL,
    npu_util_pct_min    REAL, npu_util_pct_avg    REAL, npu_util_pct_max    REAL,
    cpu_temp_c_min      REAL, cpu_temp_c_avg      REAL, cpu_temp_c_max      REAL,
    net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
    net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
    -- The triplet column set is IDENTICAL to rollup_1m: both rollup tables must
    -- stay query-compatible; any mismatch is a spec bug.
);

-- -----------------------------------------------------------------------------
-- app_config — persistent NON-secret key/value settings, shared by platforms.
-- -----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS app_config (
    "key"             TEXT PRIMARY KEY,
    value             TEXT NOT NULL,        -- TODO(schema): JSON-encode complex
                                            -- values; document encoding here
    updated_at_millis INTEGER NOT NULL
);

-- TODO(schema): define the v1 seed key set (written on first run):
--   install_id          UUIDv4 — also used by shared/specs/analytics-ping-v1.md
--   analytics_opt_out   'true'|'false'      (default 'false')
--   poll_interval_ms    default 1000         (valid range 1000–2000)
--   raw_retention_hours default 24
--   host_mode_enabled   'true'|'false'       (Host Mode OFF by default)
-- TODO(schema): secrets (sync bearer tokens, TLS keys) must NOT live in this
--   table — Keychain on macOS, DPAPI/credential store on Windows (see
--   shared/specs/sync-protocol-v1.md).

-- -----------------------------------------------------------------------------
-- Indexes
-- -----------------------------------------------------------------------------
-- Dashboard range scans and retention pruning both filter on time first.
CREATE INDEX IF NOT EXISTS idx_raw_samples_ts ON raw_samples (ts_millis);

-- TODO(store): after profiling real dashboard queries (M4), decide whether
--   covering/composite indexes are needed; do not add speculatively now.

-- -----------------------------------------------------------------------------
-- Retention & pruning — executed by the background job (see ADR-0003).
-- Deliberately NOT triggers: pruning must be batched, interruptible, and
-- low-priority so it never competes with UI reads.
-- -----------------------------------------------------------------------------
-- Implemented on macOS by MetricsStore.prune(now:) (ArgusCore); mirror it on
--   Windows (M5) and run it every ~10 minutes off the UI thread:
--   DELETE FROM raw_samples  WHERE ts_millis           < :now_ms - 86400000;   -- 24h
--   DELETE FROM rollup_1m    WHERE bucket_start_millis < :now_ms - 2592000000; -- 30d
--   DELETE FROM rollup_15m   WHERE bucket_start_millis < :now_ms - 2592000000; -- 30d
-- Space recovery (decided): PRAGMA auto_vacuum = INCREMENTAL at open +
--   PRAGMA incremental_vacuum(64) after each prune batch.
-- TODO(store): sanity-check DB size at 1s cadence (~86,400 raw rows/day) and
--   confirm the rollup horizon (30 days vs 1 year) against size targets.
