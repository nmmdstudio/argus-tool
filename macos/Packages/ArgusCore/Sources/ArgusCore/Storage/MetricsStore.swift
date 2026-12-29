import ArgusShared
import Foundation
import SQLite3

// MARK: - Connection ownership

/// Owns the raw SQLite connection so it is closed exactly once, without
/// fighting Swift 6 actor-`deinit` isolation. All statement work runs on the
/// owning `MetricsStore` actor (ADR-003 single-writer), which serializes every
/// access — the unchecked `Sendable` conformance never crosses isolation.
private final class SQLiteHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init(pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        sqlite3_close_v2(pointer)
    }
}

/// `sqlite3_bind_text`'s "copy the string" destructor hint (SQLite's own
/// SQLITE_TRANSIENT, which the C API does not expose as a symbol).
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Buffered, single-writer persistence for telemetry samples (ADR-003).
///
/// Two modes:
/// * `init()` — the original in-memory `CollectorSample` buffer (stub/test API;
///   the snapshot-persistence methods throw `noDatabase` on it).
/// * `init(databaseURL:)` — the real store: SQLite in WAL mode via the built-in
///   `SQLite3` C API (zero external dependencies), schema from
///   `shared/schema/v1.sql`, batched raw inserts, 1m/15m rollups (min/avg/max),
///   24h/30d retention pruning, history queries, and `app_config` storage.
///
/// Storage decisions (see docs/adr/0003-sqlite-concurrency-and-rollups.md):
/// * `availability_mask` bits: 0=cpu, 1=ram, 2=gpu, 3=npu, 4=thermals,
///   5=brightness, 6=network.
/// * `mem_pressure_pct` encodes `MemoryMetrics.Pressure` as 25/65/95 and
///   `thermal_state` mirrors its raw values, so the enum round-trips losslessly.
/// * A thermal reading routes to `gpu_temp_c` when its sensor name contains
///   "GPU", else `cpu_temp_c` (the schema has no sensor-name column yet, so
///   `queryRawSnapshots` labels reconstructed readings "CPU"/"GPU").
public actor MetricsStore {

    // MARK: Public types

    public enum HistoryWindow: String, CaseIterable, Identifiable, Sendable {
        case oneHour = "1h"
        case twentyFourHours = "24h"
        case sevenDays = "7d"
        case thirtyDays = "30d"

        public var id: String { rawValue }

        var milliseconds: Int64 {
            switch self {
            case .oneHour: 3_600_000
            case .twentyFourHours: 86_400_000
            case .sevenDays: 604_800_000
            case .thirtyDays: 2_592_000_000
            }
        }
    }

    public enum ExportTier: String, Sendable, Codable {
        case raw
        case oneMinute = "1m"
        case fifteenMinutes = "15m"
    }

    public struct StoreStats: Sendable, Equatable {
        public let rawCount: Int
        public let rollup1mCount: Int
        public let rollup15mCount: Int
        public let databasePath: String?

        public init(rawCount: Int, rollup1mCount: Int, rollup15mCount: Int, databasePath: String?) {
            self.rawCount = rawCount
            self.rollup1mCount = rollup1mCount
            self.rollup15mCount = rollup15mCount
            self.databasePath = databasePath
        }
    }

    public struct HistoryPoint: Identifiable, Sendable, Equatable {
        public var id: Int64 { timestampMillis }
        public let timestampMillis: Int64
        public var timestamp: Date { Date(timeIntervalSince1970: Double(timestampMillis) / 1000.0) }
        public let cpuAvg: Double
        public let cpuMax: Double
        public let memoryUsedAvg: UInt64
        public let memoryTotalBytes: UInt64
        public let gpuAvg: Double?
        public let thermalAvg: Double?
        public let netInAvg: Double
        public let netOutAvg: Double

        public init(
            timestampMillis: Int64,
            cpuAvg: Double,
            cpuMax: Double,
            memoryUsedAvg: UInt64,
            memoryTotalBytes: UInt64,
            gpuAvg: Double?,
            thermalAvg: Double?,
            netInAvg: Double,
            netOutAvg: Double
        ) {
            self.timestampMillis = timestampMillis
            self.cpuAvg = cpuAvg
            self.cpuMax = cpuMax
            self.memoryUsedAvg = memoryUsedAvg
            self.memoryTotalBytes = memoryTotalBytes
            self.gpuAvg = gpuAvg
            self.thermalAvg = thermalAvg
            self.netInAvg = netInAvg
            self.netOutAvg = netOutAvg
        }
    }

    /// One `module_samples` row (v2.sql, ADR-0007): a single metric of one
    /// module at one tick. Decoding collapses the schema's storage ambiguity:
    /// a stored `value_text` of exactly "true"/"false" reads back as `.bool` —
    /// `.bool` and `.text` metrics share `value_text` per the v2.sql mapping.
    public struct ModuleSampleRow: Sendable, Equatable {
        public let moduleID: String
        public let timestampMillis: Int64
        public let key: String
        public let value: ModuleMetricValue

        public init(moduleID: String, timestampMillis: Int64, key: String, value: ModuleMetricValue) {
            self.moduleID = moduleID
            self.timestampMillis = timestampMillis
            self.key = key
            self.value = value
        }
    }

    public enum MetricsStoreError: Error, Sendable {
        /// The store was created with the in-memory `init()` and has no database.
        case noDatabase
        case sqliteFailure(code: Int32, message: String)
    }

    // MARK: SQL constants

    /// Hard cap on snapshots waiting for the next batched insert, so a stuck
    /// flush can't balloon memory (~10 minutes of 1s samples plus slack).
    private let maxBuffer = 600

    /// Canonical v1 DDL — mirrors `shared/schema/v1.sql`; keep both in sync.
    private static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS schema_migrations (
            version           INTEGER PRIMARY KEY,
            name              TEXT    NOT NULL,
            applied_at_millis INTEGER NOT NULL
        );

        CREATE TABLE IF NOT EXISTS raw_samples (
            id                  INTEGER PRIMARY KEY,
            ts_millis           INTEGER NOT NULL,
            cpu_total_pct       REAL,
            cpu_user_pct        REAL,
            cpu_system_pct      REAL,
            load_avg_1m         REAL,
            mem_total_bytes     INTEGER NOT NULL,
            mem_used_bytes      INTEGER,
            mem_available_bytes INTEGER,
            swap_used_bytes     INTEGER,
            mem_pressure_pct    REAL,
            gpu_util_pct        REAL,
            npu_util_pct        REAL,
            npu_power_mw        INTEGER,
            cpu_temp_c          REAL,
            gpu_temp_c          REAL,
            thermal_state       TEXT,
            brightness_pct      REAL,
            net_rx_bytes_sec    REAL,
            net_tx_bytes_sec    REAL,
            availability_mask   INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS rollup_1m (
            bucket_start_millis INTEGER PRIMARY KEY,
            sample_count        INTEGER NOT NULL,
            cpu_total_pct_min REAL, cpu_total_pct_avg REAL, cpu_total_pct_max REAL,
            mem_used_bytes_min INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
            gpu_util_pct_min REAL, gpu_util_pct_avg REAL, gpu_util_pct_max REAL,
            npu_util_pct_min REAL, npu_util_pct_avg REAL, npu_util_pct_max REAL,
            cpu_temp_c_min REAL, cpu_temp_c_avg REAL, cpu_temp_c_max REAL,
            net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
            net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
        );

        CREATE TABLE IF NOT EXISTS rollup_15m (
            bucket_start_millis INTEGER PRIMARY KEY,
            sample_count        INTEGER NOT NULL,
            cpu_total_pct_min REAL, cpu_total_pct_avg REAL, cpu_total_pct_max REAL,
            mem_used_bytes_min INTEGER, mem_used_bytes_avg INTEGER, mem_used_bytes_max INTEGER,
            gpu_util_pct_min REAL, gpu_util_pct_avg REAL, gpu_util_pct_max REAL,
            npu_util_pct_min REAL, npu_util_pct_avg REAL, npu_util_pct_max REAL,
            cpu_temp_c_min REAL, cpu_temp_c_avg REAL, cpu_temp_c_max REAL,
            net_rx_bytes_sec_min REAL, net_rx_bytes_sec_avg REAL, net_rx_bytes_sec_max REAL,
            net_tx_bytes_sec_min REAL, net_tx_bytes_sec_avg REAL, net_tx_bytes_sec_max REAL
        );

        CREATE TABLE IF NOT EXISTS app_config (
            "key"               TEXT PRIMARY KEY,
            value               TEXT NOT NULL,
            updated_at_millis   INTEGER NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_raw_samples_ts ON raw_samples (ts_millis);
        """

    /// Canonical v2 DDL — mirrors `shared/schema/v2.sql`; keep both in sync.
    /// Additive-only on top of v1: re-running is a no-op (`IF NOT EXISTS`), so
    /// it is applied on every open for fresh and upgraded databases alike.
    private static let v2SchemaSQL = """
        CREATE TABLE IF NOT EXISTS module_samples (
            id          INTEGER PRIMARY KEY,
            module      TEXT    NOT NULL,
            ts_millis   INTEGER NOT NULL,
            key         TEXT    NOT NULL,
            value_num   REAL,
            value_text  TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_module_samples_mod_ts ON module_samples (module, ts_millis);

        CREATE TABLE IF NOT EXISTS events (
            id          INTEGER PRIMARY KEY,
            ts_millis   INTEGER NOT NULL,
            module      TEXT    NOT NULL,
            kind        TEXT    NOT NULL,
            text        TEXT    NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_events_ts ON events (ts_millis);
        """

    /// One wide row per `SystemSnapshot` (column order = shared/schema/v1.sql).
    private static let insertRawSQL = """
        INSERT INTO raw_samples (
            ts_millis,
            cpu_total_pct, cpu_user_pct, cpu_system_pct, load_avg_1m,
            mem_total_bytes, mem_used_bytes, mem_available_bytes, swap_used_bytes, mem_pressure_pct,
            gpu_util_pct, npu_util_pct, npu_power_mw,
            cpu_temp_c, gpu_temp_c, thermal_state,
            brightness_pct,
            net_rx_bytes_sec, net_tx_bytes_sec,
            availability_mask
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

    private static let rawSelectSQL = """
        SELECT
            ts_millis,        -- 0
            cpu_total_pct,    -- 1
            mem_total_bytes,  -- 2
            mem_used_bytes,   -- 3
            mem_pressure_pct, -- 4
            thermal_state,    -- 5
            gpu_util_pct,     -- 6
            npu_util_pct,     -- 7
            cpu_temp_c,       -- 8
            gpu_temp_c,       -- 9
            brightness_pct,   -- 10
            net_rx_bytes_sec, -- 11
            net_tx_bytes_sec  -- 12
        FROM raw_samples
        WHERE ts_millis >= ? AND ts_millis <= ?
        ORDER BY ts_millis ASC
        """

    /// 1s -> 1m. SQLite `/` between integers truncates, so
    /// `(ts_millis / 60000) * 60000` is the UTC-aligned floor of the minute.
    private static let rollup1mSQL = """
        INSERT OR REPLACE INTO rollup_1m (
            bucket_start_millis, sample_count,
            cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max,
            mem_used_bytes_min, mem_used_bytes_avg, mem_used_bytes_max,
            gpu_util_pct_min, gpu_util_pct_avg, gpu_util_pct_max,
            npu_util_pct_min, npu_util_pct_avg, npu_util_pct_max,
            cpu_temp_c_min, cpu_temp_c_avg, cpu_temp_c_max,
            net_rx_bytes_sec_min, net_rx_bytes_sec_avg, net_rx_bytes_sec_max,
            net_tx_bytes_sec_min, net_tx_bytes_sec_avg, net_tx_bytes_sec_max
        )
        SELECT
            (ts_millis / 60000) * 60000,
            COUNT(*),
            MIN(cpu_total_pct), AVG(cpu_total_pct), MAX(cpu_total_pct),
            MIN(mem_used_bytes), AVG(mem_used_bytes), MAX(mem_used_bytes),
            MIN(gpu_util_pct), AVG(gpu_util_pct), MAX(gpu_util_pct),
            MIN(npu_util_pct), AVG(npu_util_pct), MAX(npu_util_pct),
            MIN(cpu_temp_c), AVG(cpu_temp_c), MAX(cpu_temp_c),
            MIN(net_rx_bytes_sec), AVG(net_rx_bytes_sec), MAX(net_rx_bytes_sec),
            MIN(net_tx_bytes_sec), AVG(net_tx_bytes_sec), MAX(net_tx_bytes_sec)
        FROM raw_samples
        WHERE ts_millis <= ?
        GROUP BY (ts_millis / 60000) * 60000
        """

    /// 1m -> 15m: min of mins, avg of avgs (NULL buckets naturally drop out of
    /// SQLite's AVG), max of maxes, SUM of sample counts.
    private static let rollup15mSQL = """
        INSERT OR REPLACE INTO rollup_15m (
            bucket_start_millis, sample_count,
            cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max,
            mem_used_bytes_min, mem_used_bytes_avg, mem_used_bytes_max,
            gpu_util_pct_min, gpu_util_pct_avg, gpu_util_pct_max,
            npu_util_pct_min, npu_util_pct_avg, npu_util_pct_max,
            cpu_temp_c_min, cpu_temp_c_avg, cpu_temp_c_max,
            net_rx_bytes_sec_min, net_rx_bytes_sec_avg, net_rx_bytes_sec_max,
            net_tx_bytes_sec_min, net_tx_bytes_sec_avg, net_tx_bytes_sec_max
        )
        SELECT
            (bucket_start_millis / 900000) * 900000,
            SUM(sample_count),
            MIN(cpu_total_pct_min), AVG(cpu_total_pct_avg), MAX(cpu_total_pct_max),
            MIN(mem_used_bytes_min), AVG(mem_used_bytes_avg), MAX(mem_used_bytes_max),
            MIN(gpu_util_pct_min), AVG(gpu_util_pct_avg), MAX(gpu_util_pct_max),
            MIN(npu_util_pct_min), AVG(npu_util_pct_avg), MAX(npu_util_pct_max),
            MIN(cpu_temp_c_min), AVG(cpu_temp_c_avg), MAX(cpu_temp_c_max),
            MIN(net_rx_bytes_sec_min), AVG(net_rx_bytes_sec_avg), MAX(net_rx_bytes_sec_max),
            MIN(net_tx_bytes_sec_min), AVG(net_tx_bytes_sec_avg), MAX(net_tx_bytes_sec_max)
        FROM rollup_1m
        WHERE bucket_start_millis <= ?
        GROUP BY (bucket_start_millis / 900000) * 900000
        """

    // MARK: State

    /// Legacy in-memory `CollectorSample` buffer (pre-persistence API).
    private var buffer: [CollectorSample] = []

    /// `SystemSnapshot` ring buffer feeding batched inserts into `raw_samples`.
    private var snapshotBuffer: [SystemSnapshot] = []

    private let handle: SQLiteHandle?
    private let databaseURL: URL?

    // MARK: Init

    /// In-memory-only store (legacy/stub API). Snapshot persistence methods
    /// throw `MetricsStoreError.noDatabase` on instances built this way.
    public init() {
        handle = nil
        databaseURL = nil
    }

    /// Persistent store: creates the parent directory if missing, opens SQLite
    /// in WAL mode, applies the v1 schema, and seeds the baseline migration.
    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        self.handle = try Self.openDatabase(at: databaseURL)
    }

    /// Default on-disk location: `~/Library/Application Support/Argus/metrics.sqlite`.
    public static func defaultDatabaseURL() -> URL {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent("Argus", isDirectory: true)
            .appendingPathComponent("metrics.sqlite")
    }

    // MARK: Legacy in-memory CollectorSample buffer

    /// Buffer one sample; the flush timer drains these into SQLite in batches.
    public func append(_ sample: CollectorSample) {
        buffer.append(sample)
    }

    /// Number of samples waiting to be flushed.
    public var bufferedCount: Int {
        buffer.count
    }

    /// Drain the buffer, returning everything that was pending.
    public func flush() -> [CollectorSample] {
        let drained = buffer
        buffer.removeAll()
        return drained
    }

    // MARK: Snapshot buffer (raw_samples)

    /// Buffer one snapshot for the next batched insert; drops the oldest
    /// entry when the buffer exceeds `maxBuffer`.
    public func record(_ snapshot: SystemSnapshot) {
        snapshotBuffer.append(snapshot)
        if snapshotBuffer.count > maxBuffer {
            snapshotBuffer.removeFirst(snapshotBuffer.count - maxBuffer)
        }
    }

    /// Number of snapshots waiting to be inserted.
    public var bufferedSnapshotCount: Int {
        snapshotBuffer.count
    }

    /// Batch-insert every buffered snapshot into `raw_samples` in a single
    /// `BEGIN IMMEDIATE` transaction (rolled back whole on any error, so the
    /// buffer is only drained on success). Returns the number of rows inserted.
    public func flushSnapshots() throws -> Int {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        guard !snapshotBuffer.isEmpty else { return 0 }

        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try Self.withStatement(db, Self.insertRawSQL) { stmt in
                for snapshot in snapshotBuffer {
                    try Self.bind(snapshot, to: stmt)
                    try Self.stepDone(stmt)
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                }
            }
            try Self.exec(db, "COMMIT")
        } catch {
            try? Self.exec(db, "ROLLBACK")
            throw error
        }

        let inserted = snapshotBuffer.count
        snapshotBuffer.removeAll()
        return inserted
    }

    // MARK: Rollups & retention

    /// Recompute 1m rollups from `raw_samples` and 15m rollups from
    /// `rollup_1m` (min/avg/max + sample counts). `INSERT OR REPLACE` makes it
    /// idempotent; buckets at or after `now` are left out.
    public func runRollups(now: Date = .now) throws {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        let nowMs = Self.milliseconds(now)
        try Self.bindAndRun(db, Self.rollup1mSQL, nowMs)
        try Self.bindAndRun(db, Self.rollup15mSQL, nowMs)
    }

    /// Enforce retention: raw samples older than 24h and rollups older than
    /// 30d are deleted in one transaction, then reclaimed pages are returned
    /// to the file system (`auto_vacuum = INCREMENTAL`).
    public func prune(now: Date = .now) throws {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        let nowMs = Self.milliseconds(now)

        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try Self.bindAndRun(db, "DELETE FROM raw_samples WHERE ts_millis < ?", nowMs - 86_400_000)
            try Self.bindAndRun(db, "DELETE FROM rollup_1m WHERE bucket_start_millis < ?", nowMs - 2_592_000_000)
            try Self.bindAndRun(db, "DELETE FROM rollup_15m WHERE bucket_start_millis < ?", nowMs - 2_592_000_000)
            try Self.exec(db, "COMMIT")
        } catch {
            try? Self.exec(db, "ROLLBACK")
            throw error
        }

        try Self.exec(db, "PRAGMA incremental_vacuum(64);")
    }

    // MARK: History queries

    /// Chart-ready points for the dashboard. `1h` reads raw samples; `24h` and
    /// `7d` read 1m rollups (falling back to raw when rollups are empty); `30d`
    /// reads 15m rollups (falling back to 1m, then raw).
    public func queryHistory(window: HistoryWindow, now: Date = .now) throws -> [HistoryPoint] {
        guard handle != nil else { throw MetricsStoreError.noDatabase }
        let nowMs = Self.milliseconds(now)
        let startMs = nowMs - window.milliseconds

        switch window {
        case .oneHour:
            return try rawHistory(from: startMs, to: nowMs)
        case .twentyFourHours, .sevenDays:
            let rolled = try rollupHistory(table: "rollup_1m", from: startMs, to: nowMs)
            return rolled.isEmpty ? try rawHistory(from: startMs, to: nowMs) : rolled
        case .thirtyDays:
            let from15m = try rollupHistory(table: "rollup_15m", from: startMs, to: nowMs)
            if !from15m.isEmpty { return from15m }
            let from1m = try rollupHistory(table: "rollup_1m", from: startMs, to: nowMs)
            return from1m.isEmpty ? try rawHistory(from: startMs, to: nowMs) : from1m
        }
    }

    /// Reconstruct `SystemSnapshot` rows from `raw_samples`, ascending by time.
    public func queryRawSnapshots(since: Date, until: Date = .now) throws -> [SystemSnapshot] {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var snapshots: [SystemSnapshot] = []
        try Self.withStatement(db, Self.rawSelectSQL) { stmt in
            try Self.bindInt64(stmt, 1, Self.milliseconds(since))
            try Self.bindInt64(stmt, 2, Self.milliseconds(until))
            try Self.stepRows(stmt) { snapshots.append(Self.snapshot(fromRow: $0)) }
        }
        return snapshots
    }

    // MARK: app_config

    public func configValue(forKey key: String) throws -> String? {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var value: String?
        try Self.withStatement(db, "SELECT value FROM app_config WHERE \"key\" = ?") { stmt in
            try Self.bindText(stmt, 1, key)
            try Self.stepRows(stmt) {
                if value == nil { value = Self.columnText($0, 0) }
            }
        }
        return value
    }

    public func setConfigValue(_ value: String, forKey key: String, now: Date = .now) throws {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        try Self.withStatement(
            db,
            "INSERT OR REPLACE INTO app_config (\"key\", value, updated_at_millis) VALUES (?, ?, ?)"
        ) { stmt in
            try Self.bindText(stmt, 1, key)
            try Self.bindText(stmt, 2, value)
            try Self.bindInt64(stmt, 3, Self.milliseconds(now))
            try Self.stepDone(stmt)
        }
    }

    // MARK: Module samples & events (v2 — ADR-0007)

    /// Write one `module_samples` row per metric key of the snapshot, in a
    /// single transaction (rolled back whole on any error). `.number` lands
    /// in `value_num`; `.text` and `.bool` ("true"/"false") land in
    /// `value_text` (v2.sql mapping). An empty metrics dict is a no-op.
    public func record(moduleSnapshot: ModuleSnapshot) throws {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        let tsMillis = Self.milliseconds(moduleSnapshot.timestamp)
        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            try Self.withStatement(
                db,
                "INSERT INTO module_samples (module, ts_millis, key, value_num, value_text) VALUES (?, ?, ?, ?, ?)"
            ) { stmt in
                for key in moduleSnapshot.metrics.keys.sorted() {
                    guard let value = moduleSnapshot.metrics[key] else { continue }
                    try Self.bindText(stmt, 1, moduleSnapshot.moduleID)
                    try Self.bindInt64(stmt, 2, tsMillis)
                    try Self.bindText(stmt, 3, key)
                    switch value {
                    case .number(let number):
                        try Self.bindDouble(stmt, 4, number)
                        try Self.bindNull(stmt, 5)
                    case .text(let text):
                        try Self.bindNull(stmt, 4)
                        try Self.bindText(stmt, 5, text)
                    case .bool(let bool):
                        try Self.bindNull(stmt, 4)
                        try Self.bindText(stmt, 5, bool ? "true" : "false")
                    }
                    try Self.stepDone(stmt)
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                }
            }
            try Self.exec(db, "COMMIT")
        } catch {
            try? Self.exec(db, "ROLLBACK")
            throw error
        }
    }

    /// Reconstruct metric rows for one module over `[since, until]`,
    /// ascending by time then key. Rows with both value columns NULL (never
    /// written by this store) are skipped defensively.
    public func queryModuleSamples(moduleID: String, since: Date, until: Date) throws -> [ModuleSampleRow] {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var rows: [ModuleSampleRow] = []
        try Self.withStatement(
            db,
            """
            SELECT ts_millis, key, value_num, value_text
            FROM module_samples
            WHERE module = ? AND ts_millis >= ? AND ts_millis <= ?
            ORDER BY ts_millis ASC, key ASC
            """
        ) { stmt in
            try Self.bindText(stmt, 1, moduleID)
            try Self.bindInt64(stmt, 2, Self.milliseconds(since))
            try Self.bindInt64(stmt, 3, Self.milliseconds(until))
            try Self.stepRows(stmt) { stmt in
                guard let value = Self.metricValue(
                    num: Self.columnDouble(stmt, 2),
                    text: Self.columnText(stmt, 3)
                ) else { return }
                rows.append(ModuleSampleRow(
                    moduleID: moduleID,
                    timestampMillis: Self.columnInt64(stmt, 0) ?? 0,
                    key: Self.columnText(stmt, 1) ?? "",
                    value: value
                ))
            }
        }
        return rows
    }

    /// Persist one `WorkstationEvent` row. The event's `id` is not stored —
    /// the `events` table has no UUID column (v2.sql); `queryEvents` derives
    /// identity from the rowid.
    public func record(event: WorkstationEvent) throws {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        try Self.withStatement(
            db,
            "INSERT INTO events (ts_millis, module, kind, text) VALUES (?, ?, ?, ?)"
        ) { stmt in
            try Self.bindInt64(stmt, 1, Self.milliseconds(event.timestamp))
            try Self.bindText(stmt, 2, event.moduleID)
            try Self.bindText(stmt, 3, event.kind)
            try Self.bindText(stmt, 4, event.text)
            try Self.stepDone(stmt)
        }
    }

    /// Latest events, newest first (ties: later insert first), capped at
    /// `limit`. Each row's `WorkstationEvent.id` is re-derived deterministically
    /// from the rowid (see `record(event:)`), so repeated queries return
    /// identical identity.
    public func queryEvents(limit: Int = 50) throws -> [WorkstationEvent] {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var events: [WorkstationEvent] = []
        try Self.withStatement(
            db,
            """
            SELECT id, ts_millis, module, kind, text
            FROM events
            ORDER BY ts_millis DESC, id DESC
            LIMIT ?
            """
        ) { stmt in
            try Self.bindInt64(stmt, 1, Int64(limit))
            try Self.stepRows(stmt) { stmt in
                events.append(WorkstationEvent(
                    id: Self.syntheticEventUUID(rowID: Self.columnInt64(stmt, 0) ?? 0),
                    timestamp: Date(
                        timeIntervalSince1970: Double(Self.columnInt64(stmt, 1) ?? 0) / 1000.0
                    ),
                    moduleID: Self.columnText(stmt, 2) ?? "",
                    kind: Self.columnText(stmt, 3) ?? "",
                    text: Self.columnText(stmt, 4) ?? ""
                ))
            }
        }
        return events
    }

    /// `value_num` wins; a `value_text` of exactly "true"/"false" decodes as
    /// `.bool` (v2.sql stores booleans as text), anything else as `.text`.
    /// Both NULL has no representable value — callers skip such rows.
    private static func metricValue(num: Double?, text: String?) -> ModuleMetricValue? {
        if let num { return .number(num) }
        guard let text else { return nil }
        switch text {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return .text(text)
        }
    }

    /// Stable pseudo-UUID from the `events` rowid: the table has no UUID
    /// column (v2.sql), so identity is the row. The rowid's hex, zero-padded
    /// into the 8-4-4-4-12 shape, is always a valid UUID string (not
    /// RFC-4122 versioned).
    private static func syntheticEventUUID(rowID: Int64) -> UUID {
        let hex = String(format: "%032llX", UInt64(bitPattern: rowID))
        let start = hex.startIndex
        func part(_ offset: Int, _ count: Int) -> String {
            String(hex[hex.index(start, offsetBy: offset)..<hex.index(start, offsetBy: offset + count)])
        }
        return UUID(uuidString: "\(part(0, 8))-\(part(8, 4))-\(part(12, 4))-\(part(16, 4))-\(part(20, 12))")!
    }

    // MARK: Stats

    public func stats() throws -> StoreStats {
        guard handle != nil else { throw MetricsStoreError.noDatabase }
        return StoreStats(
            rawCount: try tableCount("raw_samples"),
            rollup1mCount: try tableCount("rollup_1m"),
            rollup15mCount: try tableCount("rollup_15m"),
            databasePath: databaseURL?.path
        )
    }

    private func tableCount(_ table: String) throws -> Int {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var count = 0
        try Self.withStatement(db, "SELECT COUNT(*) FROM \(table)") { stmt in
            try Self.stepRows(stmt) { count = Int(sqlite3_column_int64($0, 0)) }
        }
        return count
    }

    // MARK: - Private query helpers

    /// Raw rows map 1:1 to points (a single sample is its own min/avg/max).
    private func rawHistory(from startMs: Int64, to endMs: Int64) throws -> [HistoryPoint] {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var points: [HistoryPoint] = []
        try Self.withStatement(
            db,
            """
            SELECT ts_millis, cpu_total_pct, mem_used_bytes, mem_total_bytes,
                   gpu_util_pct, COALESCE(cpu_temp_c, gpu_temp_c),
                   net_rx_bytes_sec, net_tx_bytes_sec
            FROM raw_samples
            WHERE ts_millis >= ? AND ts_millis <= ?
            ORDER BY ts_millis ASC
            """
        ) { stmt in
            try Self.bindInt64(stmt, 1, startMs)
            try Self.bindInt64(stmt, 2, endMs)
            try Self.stepRows(stmt) { stmt in
                let cpu = Self.columnDouble(stmt, 1) ?? 0
                points.append(Self.historyPoint(
                    timestampMillis: Self.columnInt64(stmt, 0) ?? 0,
                    cpuAvg: cpu,
                    cpuMax: cpu,
                    memoryUsedAvg: Self.columnDouble(stmt, 2) ?? 0,
                    memoryTotalBytes: UInt64(clamping: Self.columnInt64(stmt, 3) ?? 0),
                    gpuAvg: Self.columnDouble(stmt, 4),
                    thermalAvg: Self.columnDouble(stmt, 5),
                    netInAvg: Self.columnDouble(stmt, 6) ?? 0,
                    netOutAvg: Self.columnDouble(stmt, 7) ?? 0
                ))
            }
        }
        return points
    }

    /// Rollup buckets map to points; `memoryTotalBytes` is not stored per
    /// rollup, so the latest raw `mem_total_bytes` is used (0 when none exists).
    private func rollupHistory(table: String, from startMs: Int64, to endMs: Int64) throws -> [HistoryPoint] {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        let memoryTotal = try latestMemoryTotalBytes()
        var points: [HistoryPoint] = []
        try Self.withStatement(
            db,
            """
            SELECT bucket_start_millis, cpu_total_pct_avg, cpu_total_pct_max,
                   mem_used_bytes_avg, gpu_util_pct_avg, cpu_temp_c_avg,
                   net_rx_bytes_sec_avg, net_tx_bytes_sec_avg
            FROM \(table)
            WHERE bucket_start_millis >= ? AND bucket_start_millis <= ?
            ORDER BY bucket_start_millis ASC
            """
        ) { stmt in
            try Self.bindInt64(stmt, 1, startMs)
            try Self.bindInt64(stmt, 2, endMs)
            try Self.stepRows(stmt) { stmt in
                points.append(Self.historyPoint(
                    timestampMillis: Self.columnInt64(stmt, 0) ?? 0,
                    cpuAvg: Self.columnDouble(stmt, 1) ?? 0,
                    cpuMax: Self.columnDouble(stmt, 2) ?? 0,
                    memoryUsedAvg: Self.columnDouble(stmt, 3) ?? 0,
                    memoryTotalBytes: memoryTotal,
                    gpuAvg: Self.columnDouble(stmt, 4),
                    thermalAvg: Self.columnDouble(stmt, 5),
                    netInAvg: Self.columnDouble(stmt, 6) ?? 0,
                    netOutAvg: Self.columnDouble(stmt, 7) ?? 0
                ))
            }
        }
        return points
    }

    private func latestMemoryTotalBytes() throws -> UInt64 {
        guard let db = handle?.pointer else { throw MetricsStoreError.noDatabase }
        var total: UInt64 = 0
        try Self.withStatement(
            db,
            "SELECT mem_total_bytes FROM raw_samples WHERE mem_total_bytes IS NOT NULL ORDER BY ts_millis DESC LIMIT 1"
        ) { stmt in
            try Self.stepRows(stmt) { total = UInt64(clamping: sqlite3_column_int64($0, 0)) }
        }
        return total
    }

    // MARK: Row <-> snapshot mapping

    private static func snapshot(fromRow stmt: OpaquePointer) -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: Double(columnInt64(stmt, 0) ?? 0) / 1000.0),
            cpu: CpuMetrics(usagePercent: columnDouble(stmt, 1) ?? 0),
            memory: MemoryMetrics(
                totalBytes: UInt64(clamping: columnInt64(stmt, 2) ?? 0),
                usedBytes: UInt64(clamping: columnInt64(stmt, 3) ?? 0),
                pressure: pressure(fromState: columnText(stmt, 5), percent: columnDouble(stmt, 4))
            ),
            gpu: columnDouble(stmt, 6).map { GpuMetrics(usagePercent: $0) },
            npu: columnDouble(stmt, 7).map { NpuMetrics(usagePercent: $0) },
            thermal: thermalReading(cpu: columnDouble(stmt, 8), gpu: columnDouble(stmt, 9)),
            network: NetworkThroughput(
                bytesPerSecondIn: Int(columnDouble(stmt, 11) ?? 0),
                bytesPerSecondOut: Int(columnDouble(stmt, 12) ?? 0)
            ),
            brightness: columnDouble(stmt, 10).map { DisplayBrightness(level: $0 / 100) }
        )
    }

    /// `thermal_state` carries the exact enum raw value; the percent reverse
    /// mapping is only a fallback for rows written by older/other clients.
    private static func pressure(fromState state: String?, percent: Double?) -> MemoryMetrics.Pressure {
        if let state, let parsed = MemoryMetrics.Pressure(rawValue: state) {
            return parsed
        }
        guard let percent else { return .nominal }
        if percent < 45 { return .nominal }
        if percent < 80 { return .warning }
        return .critical
    }

    private static func thermalReading(cpu: Double?, gpu: Double?) -> ThermalReading? {
        if let cpu { return ThermalReading(sensor: "CPU", celsius: cpu) }
        if let gpu { return ThermalReading(sensor: "GPU", celsius: gpu) }
        return nil
    }

    private static func historyPoint(
        timestampMillis: Int64,
        cpuAvg: Double,
        cpuMax: Double,
        memoryUsedAvg: Double,
        memoryTotalBytes: UInt64,
        gpuAvg: Double?,
        thermalAvg: Double?,
        netInAvg: Double,
        netOutAvg: Double
    ) -> HistoryPoint {
        HistoryPoint(
            timestampMillis: timestampMillis,
            cpuAvg: cpuAvg,
            cpuMax: cpuMax,
            memoryUsedAvg: UInt64(max(0, memoryUsedAvg).rounded()),
            memoryTotalBytes: memoryTotalBytes,
            gpuAvg: gpuAvg,
            thermalAvg: thermalAvg,
            netInAvg: netInAvg,
            netOutAvg: netOutAvg
        )
    }

    // MARK: Snapshot -> raw_samples column mapping

    private static func bind(_ snapshot: SystemSnapshot, to stmt: OpaquePointer) throws {
        let thermal = thermalColumns(for: snapshot.thermal)

        try bindInt64(stmt, 1, milliseconds(snapshot.timestamp))
        try bindDouble(stmt, 2, snapshot.cpu.usagePercent)
        try bindNull(stmt, 3)   // cpu_user_pct — not modeled in v1 snapshots
        try bindNull(stmt, 4)   // cpu_system_pct — not modeled in v1 snapshots
        try bindNull(stmt, 5)   // load_avg_1m — pending cross-platform decision
        try bindInt64(stmt, 6, Int64(clamping: snapshot.memory.totalBytes))
        try bindInt64(stmt, 7, Int64(clamping: snapshot.memory.usedBytes))
        try bindNull(stmt, 8)   // mem_available_bytes — derivable, kept NULL per schema
        try bindNull(stmt, 9)   // swap_used_bytes — not modeled in v1 snapshots
        try bindDouble(stmt, 10, pressurePercent(snapshot.memory.pressure))
        try bindDouble(stmt, 11, snapshot.gpu?.usagePercent)
        try bindDouble(stmt, 12, snapshot.npu?.usagePercent)
        try bindNull(stmt, 13)  // npu_power_mw — pending ADR-0002 spike
        try bindDouble(stmt, 14, thermal.cpu)
        try bindDouble(stmt, 15, thermal.gpu)
        try bindText(stmt, 16, snapshot.memory.pressure.rawValue)  // thermal_state
        try bindDouble(stmt, 17, snapshot.brightness.map { $0.level * 100 })
        try bindDouble(stmt, 18, Double(snapshot.network.bytesPerSecondIn))
        try bindDouble(stmt, 19, Double(snapshot.network.bytesPerSecondOut))
        try bindInt64(stmt, 20, availabilityMask(for: snapshot))
    }

    /// "GPU"-named sensors land in `gpu_temp_c`; everything else in `cpu_temp_c`.
    private static func thermalColumns(for reading: ThermalReading?) -> (cpu: Double?, gpu: Double?) {
        guard let reading else { return (nil, nil) }
        if reading.sensor.lowercased().contains("gpu") {
            return (nil, reading.celsius)
        }
        return (reading.celsius, nil)
    }

    /// nominal = 25.0, warning = 65.0, critical = 95.0 (v1.sql contract).
    private static func pressurePercent(_ pressure: MemoryMetrics.Pressure) -> Double {
        switch pressure {
        case .nominal: 25.0
        case .warning: 65.0
        case .critical: 95.0
        }
    }

    /// Bit assignments (v1.sql): 0=cpu, 1=ram, 2=gpu, 3=npu, 4=thermals,
    /// 5=brightness, 6=network. CPU/RAM/network are always present in a
    /// `SystemSnapshot`; the rest only when the domain reported this tick.
    private static func availabilityMask(for snapshot: SystemSnapshot) -> Int64 {
        var mask: Int64 = 1 << 0 | 1 << 1 | 1 << 6
        if snapshot.gpu != nil { mask |= 1 << 2 }
        if snapshot.npu != nil { mask |= 1 << 3 }
        if snapshot.thermal != nil { mask |= 1 << 4 }
        if snapshot.brightness != nil { mask |= 1 << 5 }
        return mask
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: - SQLite plumbing (static; callers serialize on the actor)

    private static func openDatabase(at url: URL) throws -> SQLiteHandle {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            throw MetricsStoreError.sqliteFailure(
                code: 0,
                message: "cannot create database directory: \(error)"
            )
        }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed"
            if let db { sqlite3_close_v2(db) }
            throw MetricsStoreError.sqliteFailure(code: rc, message: message)
        }

        let handle = SQLiteHandle(pointer: db)
        do {
            try exec(db, "PRAGMA auto_vacuum = INCREMENTAL;")
            try exec(db, "PRAGMA journal_mode = WAL;")
            try exec(db, "PRAGMA busy_timeout = 5000;")
            try exec(db, "PRAGMA synchronous = NORMAL;")
            try exec(db, schemaSQL)
            try withStatement(
                db,
                "INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) VALUES (1, 'v1-baseline', ?)"
            ) { stmt in
                try bindInt64(stmt, 1, milliseconds(Date()))
                try stepDone(stmt)
            }
            // v2 (ADR-0007): applied right after the v1 baseline; idempotent,
            // so already-upgraded databases re-run it as a no-op.
            try exec(db, v2SchemaSQL)
            try withStatement(
                db,
                "INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) VALUES (2, 'v2-workstation-modules', ?)"
            ) { stmt in
                try bindInt64(stmt, 1, milliseconds(Date()))
                try stepDone(stmt)
            }
        } catch {
            // Releasing the local handle on throw closes the connection.
            throw error
        }
        return handle
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        var messagePointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &messagePointer)
        guard rc == SQLITE_OK else {
            let message = messagePointer.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(messagePointer)
            throw MetricsStoreError.sqliteFailure(code: rc, message: "\(message) — while executing: \(sql)")
        }
    }

    private static func withStatement(
        _ db: OpaquePointer,
        _ sql: String,
        _ body: (OpaquePointer) throws -> Void
    ) throws {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw MetricsStoreError.sqliteFailure(
                code: rc,
                message: "\(String(cString: sqlite3_errmsg(db))) — while preparing: \(sql)"
            )
        }
        defer { sqlite3_finalize(stmt) }
        try body(stmt)
    }

    /// Step a write statement to completion (expects `SQLITE_DONE`).
    private static func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw MetricsStoreError.sqliteFailure(
                code: rc,
                message: String(cString: sqlite3_errmsg(sqlite3_db_handle(stmt)))
            )
        }
    }

    /// Step through every result row, then require a clean `SQLITE_DONE`.
    private static func stepRows(_ stmt: OpaquePointer, _ handleRow: (OpaquePointer) -> Void) throws {
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            handleRow(stmt)
            rc = sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            throw MetricsStoreError.sqliteFailure(
                code: rc,
                message: String(cString: sqlite3_errmsg(sqlite3_db_handle(stmt)))
            )
        }
    }

    /// Prepare + run a statement that takes a single integer parameter.
    private static func bindAndRun(_ db: OpaquePointer, _ sql: String, _ value: Int64) throws {
        try withStatement(db, sql) { stmt in
            try bindInt64(stmt, 1, value)
            try stepDone(stmt)
        }
    }

    // Binding. Optional values bind SQL NULL ("not sampled this tick").
    private static func bindInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) throws {
        let rc = value.map { sqlite3_bind_int64(stmt, index, $0) } ?? sqlite3_bind_null(stmt, index)
        try checkBind(rc, stmt, index)
    }

    private static func bindDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double?) throws {
        let rc = value.map { sqlite3_bind_double(stmt, index, $0) } ?? sqlite3_bind_null(stmt, index)
        try checkBind(rc, stmt, index)
    }

    private static func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) throws {
        let rc: Int32
        if let value {
            rc = sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            rc = sqlite3_bind_null(stmt, index)
        }
        try checkBind(rc, stmt, index)
    }

    private static func bindNull(_ stmt: OpaquePointer, _ index: Int32) throws {
        try checkBind(sqlite3_bind_null(stmt, index), stmt, index)
    }

    private static func checkBind(_ rc: Int32, _ stmt: OpaquePointer, _ index: Int32) throws {
        guard rc == SQLITE_OK else {
            throw MetricsStoreError.sqliteFailure(
                code: rc,
                message: "sqlite3_bind failed at index \(index): " +
                    String(cString: sqlite3_errmsg(sqlite3_db_handle(stmt)))
            )
        }
    }

    // Column reading. NULL stays nil and never becomes 0.
    private static func columnInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private static func columnDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return String(cString: sqlite3_column_text(stmt, index))
    }
}
