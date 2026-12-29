import ArgusCore
import ArgusShared
import Foundation
import SQLite3
import Testing

/// Validates the v2 storage contract (shared/schema/v2.sql, ADR-0007): the
/// additive migration applied on open — for fresh databases and v1-only
/// databases alike, idempotently — plus the `module_samples` and `events`
/// round-trips (Milestone 9).
@Suite
struct MetricsStoreV2Tests {

    // MARK: - Fixtures & helpers

    private static func makeDatabaseURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("argus-metrics-v2-\(UUID().uuidString).sqlite")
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

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Raw exec on a fresh connection (creates the file when missing), used
    /// to synthesize the v1-only database an older build would leave behind.
    private static func rawExec(at url: URL, _ sql: String) throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw Failure(description: "sqlite3_open_v2 failed (\(rc))")
        }
        defer { sqlite3_close_v2(db) }
        var message: UnsafeMutablePointer<CChar>?
        let execRC = sqlite3_exec(db, sql, nil, nil, &message)
        guard execRC == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "sqlite3_exec failed (\(execRC))"
            sqlite3_free(message)
            throw Failure(description: text)
        }
    }

    /// Read-only probe: every selected column of every row as text (nil for
    /// SQL NULL) — enough to pin schema facts without going through the store.
    private static func probeRows(at url: URL, _ sql: String) throws -> [[String?]] {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw Failure(description: "sqlite3_open_v2 failed (\(rc))")
        }
        defer { sqlite3_close_v2(db) }
        var stmt: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareRC == SQLITE_OK, let stmt else {
            throw Failure(description: "prepare failed — \(sql)")
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String?]] = []
        var stepRC = sqlite3_step(stmt)
        while stepRC == SQLITE_ROW {
            let count = Int(sqlite3_column_count(stmt))
            rows.append((0..<count).map { index in
                sqlite3_column_type(stmt, Int32(index)) == SQLITE_NULL
                    ? nil
                    : String(cString: sqlite3_column_text(stmt, Int32(index)))
            })
            stepRC = sqlite3_step(stmt)
        }
        guard stepRC == SQLITE_DONE else {
            throw Failure(description: "step failed (rc \(stepRC)) — \(sql)")
        }
        return rows
    }

    private static func probeInt(at url: URL, _ sql: String) throws -> Int64 {
        let rows = try probeRows(at: url, sql)
        guard let first = rows.first, let cell = first.first, let value = cell.flatMap({ Int64($0) }) else {
            throw Failure(description: "expected integer — \(sql)")
        }
        return value
    }

    private static func moduleSnapshot(
        moduleID: String,
        at date: Date,
        metrics: [String: ModuleMetricValue]
    ) -> ModuleSnapshot {
        ModuleSnapshot(
            moduleID: moduleID,
            timestamp: date,
            status: "ok",
            summary: "Ollama · qwen3:14b · 81.4 tok/s",
            metrics: metrics
        )
    }

    private static let sampleDate = Date(timeIntervalSince1970: 1_767_225_600)

    // MARK: - Migration on open

    @Test func freshDatabaseAppliesV1AndV2AndSeedsBothMigrationRows() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        _ = try MetricsStore(databaseURL: url)
        #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM schema_migrations;") == 2)
        #expect(
            try Self.probeRows(at: url, "SELECT version, name FROM schema_migrations ORDER BY version;")
                == [["1", "v1-baseline"], ["2", "v2-workstation-modules"]]
        )
        for table in ["module_samples", "events"] {
            #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM \(table);") == 0)
        }
        #expect(
            try Self.probeInt(
                at: url,
                "SELECT COUNT(*) FROM sqlite_master WHERE type='index' "
                    + "AND name IN ('idx_module_samples_mod_ts', 'idx_events_ts');"
            ) == 2
        )
    }

    @Test func existingV1OnlyDatabaseUpgradesCleanlyWithoutLosingRawSamples() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        // What an older (v1-only) build would have left behind: the baseline
        // migration row and one raw sample in the full v1 table, no v2 tables.
        try Self.rawExec(at: url, """
            CREATE TABLE schema_migrations (
                version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at_millis INTEGER NOT NULL
            );
            CREATE TABLE raw_samples (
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
            INSERT INTO schema_migrations (version, name, applied_at_millis) VALUES (1, 'v1-baseline', 0);
            INSERT INTO raw_samples (ts_millis, cpu_total_pct, mem_total_bytes, mem_used_bytes)
                VALUES (3600000, 42.5, 17179869184, 8589934592);
            """)

        let store = try MetricsStore(databaseURL: url)
        #expect(
            try Self.probeRows(at: url, "SELECT version FROM schema_migrations ORDER BY version;")
                == [["1"], ["2"]]
        )
        #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM raw_samples;") == 1)
        let snapshots = try await store.queryRawSnapshots(
            since: Date(timeIntervalSince1970: 0),
            until: Date(timeIntervalSince1970: 3600)
        )
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.memory.totalBytes == 17_179_869_184)
    }

    @Test func reopeningTheDatabaseNeverDuplicatesTheV2MigrationRow() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }

        _ = try MetricsStore(databaseURL: url)
        _ = try MetricsStore(databaseURL: url)
        _ = try MetricsStore(databaseURL: url)
        #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM schema_migrations;") == 2)
        #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM schema_migrations WHERE version = 2;") == 1)
    }

    // MARK: - module_samples round-trip

    @Test func recordAndQueryModuleSamplesRoundTripsEveryValueKind() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }
        let store = try MetricsStore(databaseURL: url)

        try await store.record(moduleSnapshot: Self.moduleSnapshot(
            moduleID: "localai",
            at: Self.sampleDate,
            metrics: [
                "decodeTokPerSec": .number(81.4),
                "engineRunning": .bool(true),
                "bottleneck": .text("VRAM spill"),
            ]
        ))

        let rows = try await store.queryModuleSamples(
            moduleID: "localai",
            since: Date(timeIntervalSince1970: 0),
            until: Self.sampleDate.addingTimeInterval(60)
        )
        #expect(rows.map(\.key) == ["bottleneck", "decodeTokPerSec", "engineRunning"])
        #expect(rows.map(\.value) == [.text("VRAM spill"), .number(81.4), .bool(true)])
        #expect(rows.allSatisfy { $0.moduleID == "localai" && $0.timestampMillis == Self.millis(Self.sampleDate) })
    }

    @Test func queryModuleSamplesFiltersByModuleAndWindow() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }
        let store = try MetricsStore(databaseURL: url)

        try await store.record(moduleSnapshot: Self.moduleSnapshot(
            moduleID: "localai",
            at: Self.sampleDate,
            metrics: ["decodeTokPerSec": .number(81.4)]
        ))
        try await store.record(moduleSnapshot: Self.moduleSnapshot(
            moduleID: "usage",
            at: Self.sampleDate,
            metrics: ["totalTokens": .number(1_000)]
        ))
        try await store.record(moduleSnapshot: Self.moduleSnapshot(
            moduleID: "localai",
            at: Self.sampleDate.addingTimeInterval(-3_600_000),
            metrics: ["decodeTokPerSec": .number(1.0)]
        ))

        // Only the in-window rows of the requested module come back.
        let inWindow = try await store.queryModuleSamples(
            moduleID: "localai",
            since: Self.sampleDate.addingTimeInterval(-1_000),
            until: Self.sampleDate.addingTimeInterval(1_000)
        )
        #expect(inWindow.count == 1)
        #expect(inWindow.first?.key == "decodeTokPerSec")
        #expect(inWindow.first?.value == .number(81.4))

        let otherModule = try await store.queryModuleSamples(
            moduleID: "usage",
            since: Self.sampleDate.addingTimeInterval(-1_000),
            until: Self.sampleDate.addingTimeInterval(1_000)
        )
        #expect(otherModule.map(\.key) == ["totalTokens"])

        // A window that contains nothing returns empty — NULL is never 0.
        let none = try await store.queryModuleSamples(
            moduleID: "localai",
            since: Self.sampleDate.addingTimeInterval(60),
            until: Self.sampleDate.addingTimeInterval(120)
        )
        #expect(none.isEmpty)
    }

    @Test func recordModuleSnapshotWithNoMetricsWritesNoRows() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }
        let store = try MetricsStore(databaseURL: url)

        try await store.record(moduleSnapshot: Self.moduleSnapshot(moduleID: "localai", at: Self.sampleDate, metrics: [:]))
        let rows = try await store.queryModuleSamples(
            moduleID: "localai",
            since: Date(timeIntervalSince1970: 0),
            until: Self.sampleDate.addingTimeInterval(60)
        )
        #expect(rows.isEmpty)
        #expect(try Self.probeInt(at: url, "SELECT COUNT(*) FROM module_samples;") == 0)
    }

    // MARK: - events round-trip

    @Test func recordAndQueryEventsReturnReverseChronologicalRowsAndRespectLimit() async throws {
        let url = Self.makeDatabaseURL()
        defer { Self.cleanupDatabase(at: url) }
        let store = try MetricsStore(databaseURL: url)

        for (index, seconds) in [0, 10, 20].enumerated() {
            try await store.record(event: WorkstationEvent(
                id: UUID(),
                timestamp: Self.sampleDate.addingTimeInterval(TimeInterval(seconds)),
                moduleID: "workstation",
                kind: "event-\(index)",
                text: "iOS dist cert expires in \(9 - index) days."
            ))
        }

        let events = try await store.queryEvents()
        #expect(events.map(\.kind) == ["event-2", "event-1", "event-0"])
        #expect(events.map(\.timestamp) == [
            Self.sampleDate.addingTimeInterval(20),
            Self.sampleDate.addingTimeInterval(10),
            Self.sampleDate,
        ])

        let limited = try await store.queryEvents(limit: 2)
        #expect(limited.map(\.kind) == ["event-2", "event-1"])

        // Identity is re-derived from the rowid, so repeated queries agree.
        #expect(try await store.queryEvents() == events)
    }

    // MARK: - in-memory store guards

    @Test func v2MethodsWithoutADatabaseThrowNoDatabase() async throws {
        let store = MetricsStore()
        let snapshot = Self.moduleSnapshot(moduleID: "localai", at: Self.sampleDate, metrics: [:])
        let event = WorkstationEvent(
            id: UUID(),
            timestamp: Self.sampleDate,
            moduleID: "workstation",
            kind: "cert-expiring",
            text: "iOS dist cert expires in 9 days."
        )
        await #expect(throws: MetricsStore.MetricsStoreError.self) {
            try await store.record(moduleSnapshot: snapshot)
        }
        await #expect(throws: MetricsStore.MetricsStoreError.self) {
            try await store.record(event: event)
        }
        await #expect(throws: MetricsStore.MetricsStoreError.self) {
            _ = try await store.queryModuleSamples(moduleID: "localai", since: Self.sampleDate, until: Self.sampleDate)
        }
        await #expect(throws: MetricsStore.MetricsStoreError.self) {
            _ = try await store.queryEvents()
        }
    }
}
