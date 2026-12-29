import ArgusCore
import ArgusShared
import Foundation
import SQLite3
import Testing

/// Validates the SQLite-backed `MetricsStore` against `shared/schema/v1.sql`
/// (WAL, raw samples, 1m/15m rollups, retention pruning, app_config) and the
/// `export-v1` envelope helpers on `MetricsExporter` (ROADMAP M1).
@Suite
struct MetricsStoreSQLiteTests {

    // MARK: - Fixtures & helpers

    private static func makeDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("argus-metrics-\(UUID().uuidString).sqlite")
    }

    /// Remove the database file plus its WAL/SHM sidecars.
    private static func cleanupDatabase(at url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: url)
        try? fm.removeItem(at: URL(fileURLWithPath: url.path + "-wal"))
        try? fm.removeItem(at: URL(fileURLWithPath: url.path + "-shm"))
    }

    private static func millis(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func snapshot(
        at date: Date,
        cpu: Double,
        memTotal: UInt64,
        memUsed: UInt64,
        pressure: MemoryMetrics.Pressure = .nominal,
        gpu: Double? = nil,
        npu: Double? = nil,
        thermal: ThermalReading? = nil,
        netIn: Int = 0,
        netOut: Int = 0,
        brightness: Double? = nil
    ) -> SystemSnapshot {
        SystemSnapshot(
            timestamp: date,
            cpu: CpuMetrics(usagePercent: cpu),
            memory: MemoryMetrics(totalBytes: memTotal, usedBytes: memUsed, pressure: pressure),
            gpu: gpu.map { GpuMetrics(usagePercent: $0) },
            npu: npu.map { NpuMetrics(usagePercent: $0) },
            thermal: thermal,
            network: NetworkThroughput(bytesPerSecondIn: netIn, bytesPerSecondOut: netOut),
            brightness: brightness.map { DisplayBrightness(level: $0) }
        )
    }

    /// A second, direct SQLite connection so tests can inspect the on-disk
    /// database (WAL mode, migration seed, availability masks, rollup
    /// aggregates) without going through the store's own API.
    private final class TestConnection {
        struct Failure: Error, CustomStringConvertible {
            let description: String
        }

        enum Value {
            case int(Int64)
            case double(Double)
            case text(String)
            case null
        }

        private let db: OpaquePointer?

        init(url: URL) throws {
            var db: OpaquePointer?
            let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
            guard rc == SQLITE_OK, let db else {
                let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
                if let db { sqlite3_close_v2(db) }
                throw Failure(description: message)
            }
            self.db = db
        }

        deinit {
            sqlite3_close_v2(db)
        }

        func firstRow(_ sql: String) throws -> [Value] {
            guard let db else { throw Failure(description: "connection closed") }
            var stmt: OpaquePointer?
            let prepareRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard prepareRC == SQLITE_OK, let stmt else {
                throw Failure(
                    description: "prepare failed: \(String(cString: sqlite3_errmsg(db))) — \(sql)"
                )
            }
            defer { sqlite3_finalize(stmt) }
            let stepRC = sqlite3_step(stmt)
            guard stepRC == SQLITE_ROW else {
                throw Failure(description: "no row (rc \(stepRC)) — \(sql)")
            }
            let count = Int(sqlite3_column_count(stmt))
            return (0..<count).map { index in
                switch sqlite3_column_type(stmt, Int32(index)) {
                case SQLITE_NULL: return .null
                case SQLITE_INTEGER: return .int(sqlite3_column_int64(stmt, Int32(index)))
                case SQLITE_FLOAT: return .double(sqlite3_column_double(stmt, Int32(index)))
                default: return .text(String(cString: sqlite3_column_text(stmt, Int32(index))))
                }
            }
        }

        func scalarInt(_ sql: String) throws -> Int64 {
            guard case let .int(value) = try firstRow(sql).first else {
                throw Failure(description: "expected integer — \(sql)")
            }
            return value
        }

        func scalarDouble(_ sql: String) throws -> Double {
            guard case let .double(value) = try firstRow(sql).first else {
                throw Failure(description: "expected real — \(sql)")
            }
            return value
        }

        func scalarText(_ sql: String) throws -> String? {
            guard let first = try firstRow(sql).first else { return nil }
            switch first {
            case let .text(value): return value
            case .null: return nil
            default: throw Failure(description: "expected text — \(sql)")
            }
        }

        /// First row with every column as `Double?` (NULL -> nil), for
        /// asserting a whole rollup row at once.
        func numericRow(_ sql: String) throws -> [Double?] {
            try firstRow(sql).map {
                if case let .int(v) = $0 { return Double(v) }
                if case let .double(v) = $0 { return v }
                return nil
            }
        }
    }

    // MARK: - Open & schema

    @Test func openEnablesWALAndSeedsBaselineMigration() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        let stats = try await store.stats()
        #expect(stats.rawCount == 0)
        #expect(stats.rollup1mCount == 0)
        #expect(stats.rollup15mCount == 0)
        #expect(stats.databasePath == url.path)

        let conn = try TestConnection(url: url)
        #expect(try conn.scalarText("PRAGMA journal_mode;") == "wal")
        #expect(try conn.scalarInt("SELECT COUNT(*) FROM schema_migrations;") == 2)
        #expect(try conn.scalarInt("SELECT MIN(version) FROM schema_migrations;") == 1)
        #expect(try conn.scalarInt("SELECT MAX(version) FROM schema_migrations;") == 2)
        #expect(try conn.scalarText("SELECT name FROM schema_migrations WHERE version = 1;") == "v1-baseline")
        #expect(try conn.scalarText("SELECT name FROM schema_migrations WHERE version = 2;") == "v2-workstation-modules")

        // Reopening the same database must not duplicate migration rows.
        _ = try MetricsStore(databaseURL: url)
        #expect(try conn.scalarInt("SELECT COUNT(*) FROM schema_migrations;") == 2)
    }

    // MARK: - record / flush / round-trip

    @Test func recordFlushPersistsAndRoundTripsSnapshots() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        let base = Date(timeIntervalSince1970: 1_700_000_000)  // 2023-11-14T22:13:20Z

        let full = SystemSnapshot(
            timestamp: base,
            cpu: CpuMetrics(usagePercent: 42.5),
            memory: MemoryMetrics(
                totalBytes: 34_359_738_368,
                usedBytes: 17_179_869_184,
                pressure: .warning
            ),
            gpu: GpuMetrics(usagePercent: 88.8),
            npu: NpuMetrics(usagePercent: 12.3),
            thermal: ThermalReading(sensor: "GPU", celsius: 65.5),
            network: NetworkThroughput(bytesPerSecondIn: 1_048_576, bytesPerSecondOut: 131_072),
            brightness: DisplayBrightness(level: 0.75)
        )
        let minimal = SystemSnapshot(
            timestamp: base.addingTimeInterval(10),
            cpu: CpuMetrics(usagePercent: 10),
            memory: MemoryMetrics(totalBytes: 8_000, usedBytes: 4_000, pressure: .critical),
            network: NetworkThroughput(bytesPerSecondIn: 500, bytesPerSecondOut: 50)
        )

        await store.record(full)
        await store.record(minimal)
        let buffered = await store.bufferedSnapshotCount
        #expect(buffered == 2)

        let inserted = try await store.flushSnapshots()
        #expect(inserted == 2)
        let afterFlush = await store.bufferedSnapshotCount
        #expect(afterFlush == 0)

        let conn = try TestConnection(url: url)
        let baseMs = Self.millis(base)
        let minimalMs = Self.millis(minimal.timestamp)

        // availability_mask bits: 0=cpu 1=ram 2=gpu 3=npu 4=thermals 5=brightness 6=network
        #expect(try conn.scalarInt("SELECT availability_mask FROM raw_samples WHERE ts_millis = \(baseMs)") == 127)
        #expect(try conn.scalarInt("SELECT availability_mask FROM raw_samples WHERE ts_millis = \(minimalMs)") == 67)

        // Pressure mapping (25/65/95) and thermal_state mirroring the enum.
        #expect(try conn.scalarText("SELECT thermal_state FROM raw_samples WHERE ts_millis = \(baseMs)") == "warning")
        #expect(try conn.scalarDouble("SELECT mem_pressure_pct FROM raw_samples WHERE ts_millis = \(baseMs)") == 65.0)
        #expect(try conn.scalarText("SELECT thermal_state FROM raw_samples WHERE ts_millis = \(minimalMs)") == "critical")
        #expect(try conn.scalarDouble("SELECT mem_pressure_pct FROM raw_samples WHERE ts_millis = \(minimalMs)") == 95.0)

        // "GPU" thermal routes to gpu_temp_c; cpu_temp_c stays NULL.
        #expect(try conn.scalarDouble("SELECT gpu_temp_c FROM raw_samples WHERE ts_millis = \(baseMs)") == 65.5)
        #expect(try conn.scalarInt("SELECT COUNT(*) FROM raw_samples WHERE cpu_temp_c IS NULL") == 2)
        #expect(try conn.scalarDouble("SELECT brightness_pct FROM raw_samples WHERE ts_millis = \(baseMs)") == 75.0)

        // stats() counts and path.
        let stats = try await store.stats()
        #expect(stats.rawCount == 2)
        #expect(stats.rollup1mCount == 0)
        #expect(stats.rollup15mCount == 0)
        #expect(stats.databasePath == url.path)

        // Round-trip: optionals come back as nil, everything else bit-exact.
        let reconstructed = try await store.queryRawSnapshots(
            since: base.addingTimeInterval(-1),
            until: base.addingTimeInterval(60)
        )
        #expect(reconstructed == [full, minimal])
    }

    // MARK: - Rollups

    @Test func runRollupsComputes1mAnd15mAggregates() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        // 2023-11-14T22:13:00Z — aligned to a 1-minute boundary.
        let t0 = Date(timeIntervalSince1970: 1_699_999_980)
        let bucketA = Self.millis(t0)             // 1_699_999_980_000
        let bucketB = bucketA + 60_000

        let snapshots = [
            Self.snapshot(at: t0, cpu: 10, memTotal: 16_000, memUsed: 100, gpu: 5),
            Self.snapshot(at: t0.addingTimeInterval(10), cpu: 20, memTotal: 16_000, memUsed: 200, gpu: 15),
            Self.snapshot(at: t0.addingTimeInterval(20), cpu: 30, memTotal: 16_000, memUsed: 300, gpu: 25),
            Self.snapshot(at: t0.addingTimeInterval(60), cpu: 40, memTotal: 16_000, memUsed: 400),
            Self.snapshot(at: t0.addingTimeInterval(70), cpu: 60, memTotal: 16_000, memUsed: 600)
        ]
        for snapshot in snapshots {
            await store.record(snapshot)
        }
        _ = try await store.flushSnapshots()
        try await store.runRollups(now: t0.addingTimeInterval(120))

        let conn = try TestConnection(url: url)

        // 1m: min/avg/max per bucket + contributing raw row count.
        #expect(
            try conn.numericRow(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max, "
                    + "mem_used_bytes_min, mem_used_bytes_avg, mem_used_bytes_max "
                    + "FROM rollup_1m WHERE bucket_start_millis = \(bucketA)"
            ) == [3, 10, 20, 30, 100, 200, 300]
        )
        #expect(
            try conn.numericRow(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max "
                    + "FROM rollup_1m WHERE bucket_start_millis = \(bucketB)"
            ) == [2, 40, 50, 60]
        )
        // GPU averaged only over bucket-A rows that actually sampled it.
        #expect(try conn.scalarDouble("SELECT gpu_util_pct_avg FROM rollup_1m WHERE bucket_start_millis = \(bucketA)") == 15.0)
        #expect(try conn.scalarInt("SELECT COUNT(*) FROM rollup_1m WHERE gpu_util_pct_avg IS NULL") == 1)

        // 15m: min of mins, avg of the 1m avgs, max of maxes, summed counts.
        let bucket15 = (bucketA / 900_000) * 900_000
        #expect(
            try conn.numericRow(
                "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max "
                    + "FROM rollup_15m WHERE bucket_start_millis = \(bucket15)"
            ) == [5, 10, 35, 60]
        )

        let stats = try await store.stats()
        #expect(stats.rawCount == 5)
        #expect(stats.rollup1mCount == 2)
        #expect(stats.rollup15mCount == 1)
    }

    // MARK: - Retention

    @Test func pruneEnforcesRaw24hAndRollup30dWindows() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let snapshots = [
            // 31 days old: raw (>24h) and rollups (>30d) both pruned.
            Self.snapshot(at: now.addingTimeInterval(-31 * 86_400), cpu: 11, memTotal: 16_000, memUsed: 1_100),
            // 2 days old: raw pruned (24h), but its rollups survive (30d).
            Self.snapshot(at: now.addingTimeInterval(-2 * 86_400), cpu: 22, memTotal: 16_000, memUsed: 2_200),
            // 1 hour old: kept everywhere.
            Self.snapshot(at: now.addingTimeInterval(-3_600), cpu: 33, memTotal: 16_000, memUsed: 3_300)
        ]
        for snapshot in snapshots {
            await store.record(snapshot)
        }
        _ = try await store.flushSnapshots()
        try await store.runRollups(now: now)
        try await store.prune(now: now)

        let stats = try await store.stats()
        #expect(stats.rawCount == 1)
        #expect(stats.rollup1mCount == 2)
        #expect(stats.rollup15mCount == 2)

        let remaining = try await store.queryRawSnapshots(
            since: now.addingTimeInterval(-3 * 86_400),
            until: now
        )
        #expect(remaining.count == 1)
        #expect(remaining.first?.cpu.usagePercent == 33)

        // The 7d history still resolves from the surviving 1m rollups.
        let history = try await store.queryHistory(window: .sevenDays, now: now)
        #expect(history.count == 2)
    }

    // MARK: - History queries

    @Test func queryHistoryCoversEveryWindow() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // Three samples inside one 1-minute bucket, all within the last hour.
        let snapshots = [
            Self.snapshot(
                at: now.addingTimeInterval(-59), cpu: 10, memTotal: 16_000, memUsed: 100,
                gpu: 80, thermal: ThermalReading(sensor: "CPU", celsius: 70), netIn: 1_000, netOut: 200
            ),
            Self.snapshot(
                at: now.addingTimeInterval(-58), cpu: 50, memTotal: 16_000, memUsed: 500,
                gpu: 90, thermal: ThermalReading(sensor: "CPU", celsius: 72), netIn: 2_000, netOut: 400
            ),
            Self.snapshot(
                at: now.addingTimeInterval(-57), cpu: 90, memTotal: 16_000, memUsed: 900,
                gpu: 100, thermal: ThermalReading(sensor: "CPU", celsius: 74), netIn: 3_000, netOut: 600
            )
        ]
        for snapshot in snapshots {
            await store.record(snapshot)
        }
        _ = try await store.flushSnapshots()
        try await store.runRollups(now: now)

        // 1h — straight from raw_samples, ascending, a sample is its own avg/max.
        let oneHour = try await store.queryHistory(window: .oneHour, now: now)
        #expect(oneHour.count == 3)
        #expect(oneHour.map(\.cpuAvg) == [10, 50, 90])
        #expect(oneHour.map(\.cpuMax) == [10, 50, 90])
        #expect(oneHour.map(\.memoryUsedAvg) == [100, 500, 900])
        #expect(oneHour.map(\.memoryTotalBytes) == [16_000, 16_000, 16_000])
        #expect(oneHour.map(\.gpuAvg) == [80, 90, 100])
        #expect(oneHour.map(\.thermalAvg) == [70, 72, 74])
        #expect(oneHour.map(\.netInAvg) == [1_000, 2_000, 3_000])
        #expect(oneHour.map(\.netOutAvg) == [200, 400, 600])
        #expect(oneHour.map(\.timestampMillis) == oneHour.map(\.timestampMillis).sorted())

        // 24h / 7d — from rollup_1m: one bucket aggregating all three samples.
        for window in [MetricsStore.HistoryWindow.twentyFourHours, .sevenDays] {
            let points = try await store.queryHistory(window: window, now: now)
            #expect(points.count == 1)
            let point = try #require(points.first)
            #expect(point.cpuAvg == 50)
            #expect(point.cpuMax == 90)
            #expect(point.memoryUsedAvg == 500)
            #expect(point.memoryTotalBytes == 16_000)  // from the latest raw row
            #expect(point.gpuAvg == 90)
            #expect(point.thermalAvg == 72)
            #expect(point.netInAvg == 2_000)
        }

        // 30d — from rollup_15m (rolled up from the single 1m bucket).
        let thirtyDays = try await store.queryHistory(window: .thirtyDays, now: now)
        #expect(thirtyDays.count == 1)
        let rolled = try #require(thirtyDays.first)
        #expect(rolled.cpuAvg == 50)
        #expect(rolled.cpuMax == 90)
    }

    @Test func queryHistoryFallsBackToRawWhenRollupsMissing() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // NOTE: no runRollups() — rollup tables stay empty.
        await store.record(Self.snapshot(at: now.addingTimeInterval(-100), cpu: 100, memTotal: 4_000, memUsed: 1_000))
        await store.record(Self.snapshot(at: now.addingTimeInterval(-50), cpu: 50, memTotal: 4_000, memUsed: 1_000))
        _ = try await store.flushSnapshots()

        for window in MetricsStore.HistoryWindow.allCases {
            let points = try await store.queryHistory(window: window, now: now)
            #expect(points.count == 2, "\(window.rawValue) fell back to raw")
            #expect(points.map(\.cpuAvg) == [100, 50])
            #expect(points.map(\.memoryTotalBytes) == [4_000, 4_000])
            #expect(points.compactMap(\.gpuAvg).isEmpty)
            #expect(points.compactMap(\.thermalAvg).isEmpty)
        }
    }

    // MARK: - app_config

    @Test func configRoundTripsAndOverwrites() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        let store = try MetricsStore(databaseURL: url)
        #expect(try await store.configValue(forKey: "missing") == nil)

        try await store.setConfigValue("first", forKey: "install_label")
        #expect(try await store.configValue(forKey: "install_label") == "first")

        try await store.setConfigValue("second", forKey: "install_label")
        #expect(try await store.configValue(forKey: "install_label") == "second")

        try await store.setConfigValue("true", forKey: "analytics_opt_out")
        #expect(try await store.configValue(forKey: "analytics_opt_out") == "true")
        #expect(try await store.configValue(forKey: "install_label") == "second")
    }

    // MARK: - export-v1 envelope

    @Test func exportEnvelopeJSONEmitsSpecKeysAndRoundTripsSamples() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)  // 2023-11-14T22:13:20Z
        let end = start.addingTimeInterval(3_600)                // 2023-11-14T23:13:20Z
        let snapshots = [
            Self.snapshot(
                at: start, cpu: 42.5, memTotal: 34_359_738_368, memUsed: 17_179_869_184,
                pressure: .warning, gpu: 88.8, npu: 12.3,
                thermal: ThermalReading(sensor: "GPU", celsius: 65.5),
                netIn: 1_048_576, netOut: 131_072, brightness: 0.75
            ),
            Self.snapshot(
                at: end, cpu: 10, memTotal: 8_000, memUsed: 4_000,
                pressure: .critical, netIn: 500, netOut: 50
            )
        ]

        let data = try MetricsExporter.exportEnvelopeJSON(
            snapshots: snapshots,
            tier: .oneMinute,
            windowStart: start,
            windowEnd: end
        )

        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["spec"] as? String == "argus-export")
        #expect(object["version"] as? Int == 1)
        #expect(object["tier"] as? String == "1m")
        let generatedAt = try #require(object["generated_at"] as? String)
        #expect(generatedAt.contains("T") && generatedAt.hasSuffix("Z"))
        let window = try #require(object["window"] as? [String: Any])
        #expect(window["start"] as? String == "2023-11-14T22:13:20Z")
        #expect(window["end"] as? String == "2023-11-14T23:13:20Z")
        let host = try #require(object["host"] as? [String: Any])
        #expect(host["platform"] as? String == "macos")
        #expect(host["argus_version"] as? String == "0.1.0")

        let samples = try #require(object["samples"] as? [[String: Any]])
        #expect(samples.count == 2)
        let samplesData = try JSONSerialization.data(withJSONObject: samples)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode([SystemSnapshot].self, from: samplesData) == snapshots)

        // Custom host fields flow through.
        let windowsData = try MetricsExporter.exportEnvelopeJSON(
            snapshots: [],
            tier: .fifteenMinutes,
            windowStart: start,
            windowEnd: end,
            platform: "windows",
            argusVersion: "9.9.9"
        )
        let windowsObject = try #require(
            try JSONSerialization.jsonObject(with: windowsData) as? [String: Any]
        )
        #expect(windowsObject["tier"] as? String == "15m")
        let windowsHost = try #require(windowsObject["host"] as? [String: Any])
        #expect(windowsHost["platform"] as? String == "windows")
        #expect(windowsHost["argus_version"] as? String == "9.9.9")
    }

    @Test func suggestedFilenameIsUTCAndColonFree() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(3_600)

        let csv = MetricsExporter.suggestedFilename(
            tier: .raw, fileExtension: ".csv", start: start, end: end
        )
        #expect(csv == "argus_raw_20231114T221320Z_20231114T231320Z.csv")

        let json = MetricsExporter.suggestedFilename(
            tier: .fifteenMinutes, fileExtension: "json", start: start, end: end
        )
        #expect(json == "argus_15m_20231114T221320Z_20231114T231320Z.json")

        #expect(!csv.contains(":"))
        #expect(!json.contains(":"))
    }
}
