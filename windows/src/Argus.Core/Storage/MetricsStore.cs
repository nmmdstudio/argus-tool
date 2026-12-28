using Argus.Core.Models;
using Microsoft.Data.Sqlite;

namespace Argus.Core.Storage;

/// <summary>
/// Buffered, single-writer persistence for telemetry samples (ADR-0003),
/// implemented with <c>Microsoft.Data.Sqlite</c> against
/// <c>shared/schema/v1.sql</c>. Mirrors macOS <c>ArgusCore.MetricsStore</c>:
/// <list type="bullet">
/// <item>WAL mode + the v1 pragma profile at open (auto_vacuum INCREMENTAL,
/// busy_timeout 5000, synchronous NORMAL).</item>
/// <item>Snapshots accumulate in a ring buffer (MaxBuffer) and flush as one
/// batched insert transaction.</item>
/// <item>Rollups 1s → 1m → 15m (min/avg/max; 15m computed from 1m).</item>
/// <item>Retention pruning: raw 24h, rollups 30d, then incremental_vacuum(64).</item>
/// </list>
/// All methods serialize on an async gate (single-writer discipline); the
/// UI only ever reads.
/// </summary>
public sealed class MetricsStore : IAsyncDisposable
{
    // MARK: Public types

    /// <summary>Dashboard history windows with raw/rollup tier fallbacks.</summary>
    public enum HistoryWindow
    {
        OneHour,
        TwentyFourHours,
        SevenDays,
        ThirtyDays,
    }

    public static string HistoryWindowToString(HistoryWindow window) => window switch
    {
        HistoryWindow.OneHour => "1h",
        HistoryWindow.TwentyFourHours => "24h",
        HistoryWindow.SevenDays => "7d",
        HistoryWindow.ThirtyDays => "30d",
        _ => throw new ArgumentOutOfRangeException(nameof(window)),
    };

    /// <summary>Resolution tiers of the export-v1 spec.</summary>
    public enum ExportTier
    {
        Raw,
        OneMinute,
        FifteenMinutes,
    }

    public static string ExportTierToString(ExportTier tier) => tier switch
    {
        ExportTier.Raw => "raw",
        ExportTier.OneMinute => "1m",
        ExportTier.FifteenMinutes => "15m",
        _ => throw new ArgumentOutOfRangeException(nameof(tier)),
    };

    /// <summary>Row counts for the Settings / diagnostics view.</summary>
    public sealed record StoreStats(
        long RawCount,
        long Rollup1mCount,
        long Rollup15mCount,
        string? DatabasePath);

    /// <summary>One chart-ready point (raw row or rollup bucket).</summary>
    public sealed record HistoryPoint(
        long TimestampMillis,
        double CpuAvg,
        double CpuMax,
        ulong MemoryUsedAvg,
        ulong MemoryTotalBytes,
        double? GpuAvg,
        double? ThermalAvg,
        double NetInAvg,
        double NetOutAvg)
    {
        public DateTimeOffset Timestamp =>
            DateTimeOffset.FromUnixTimeMilliseconds(TimestampMillis).ToUniversalTime();
    }

    // MARK: SQL constants

    /// <summary>Hard cap on snapshots waiting for the next batched insert.</summary>
    public const int MaxBuffer = 600;

    /// <summary>Canonical v1 DDL — mirrors shared/schema/v1.sql verbatim; keep both in sync.</summary>
    private const string SchemaSql = """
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
            swap_used_bytes      INTEGER,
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
        """;

    /// <summary>One wide row per <see cref="SystemSnapshot"/> (column order = shared/schema/v1.sql).</summary>
    private const string InsertRawSql = """
        INSERT INTO raw_samples (
            ts_millis,
            cpu_total_pct, cpu_user_pct, cpu_system_pct, load_avg_1m,
            mem_total_bytes, mem_used_bytes, mem_available_bytes, swap_used_bytes, mem_pressure_pct,
            gpu_util_pct, npu_util_pct, npu_power_mw,
            cpu_temp_c, gpu_temp_c, thermal_state,
            brightness_pct,
            net_rx_bytes_sec, net_tx_bytes_sec,
            availability_mask
        ) VALUES (
            @ts_millis,
            @cpu_total_pct, @cpu_user_pct, @cpu_system_pct, @load_avg_1m,
            @mem_total_bytes, @mem_used_bytes, @mem_available_bytes, @swap_used_bytes, @mem_pressure_pct,
            @gpu_util_pct, @npu_util_pct, @npu_power_mw,
            @cpu_temp_c, @gpu_temp_c, @thermal_state,
            @brightness_pct,
            @net_rx_bytes_sec, @net_tx_bytes_sec,
            @availability_mask
        )
        """;

    private const string RawSelectSql = """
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
        WHERE ts_millis >= @since AND ts_millis <= @until
        ORDER BY ts_millis ASC
        """;

    /// <summary>1s → 1m. SQLite <c>/</c> between integers truncates, so <c>(ts/60000)*60000</c> floors to the UTC minute.</summary>
    private const string Rollup1mSql = """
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
        WHERE ts_millis <= @now
        GROUP BY (ts_millis / 60000) * 60000
        """;

    /// <summary>1m → 15m: min of mins, avg of avgs, max of maxes, SUM of sample counts.</summary>
    private const string Rollup15mSql = """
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
        WHERE bucket_start_millis <= @now
        GROUP BY (bucket_start_millis / 900000) * 900000
        """;

    // MARK: State

    private readonly Queue<SystemSnapshot> _snapshotBuffer = new();
    private readonly SqliteConnection _connection;
    private readonly SemaphoreSlim _gate = new(1, 1);
    private readonly string? _databasePath;
    private bool _disposed;

    // MARK: Init

    /// <summary>
    /// Opens (or creates) the store. <paramref name="databasePath"/> null or
    /// ":memory:" gives a volatile in-memory store (tests, degraded mode).
    /// </summary>
    public MetricsStore(string? databasePath = null)
    {
        _databasePath = databasePath is null or ":memory:" ? null : databasePath;
        var dataSource = databasePath ?? ":memory:";
        if (_databasePath is not null)
        {
            var directory = Path.GetDirectoryName(_databasePath);
            if (!string.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }
        }

        _connection = new SqliteConnection($"Data Source={dataSource}");
        _connection.Open();
        ApplySchema();
    }

    /// <summary>Default on-disk location: <c>%LOCALAPPDATA%\Argus\metrics.sqlite</c>.</summary>
    public static string DefaultDatabasePath()
    {
        var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (string.IsNullOrEmpty(localAppData))
        {
            localAppData = Path.GetTempPath();
        }
        return Path.Combine(localAppData, "Argus", "metrics.sqlite");
    }

    /// <summary>Applies the v1 pragma profile + DDL and seeds the baseline migration row.</summary>
    private void ApplySchema()
    {
        Exec("PRAGMA auto_vacuum = INCREMENTAL;");
        Exec("PRAGMA journal_mode = WAL;");
        Exec("PRAGMA busy_timeout = 5000;");
        Exec("PRAGMA synchronous = NORMAL;");
        Exec("PRAGMA foreign_keys = ON;");
        Exec(SchemaSql);
        Exec(
            "INSERT OR IGNORE INTO schema_migrations (version, name, applied_at_millis) VALUES (1, 'v1-baseline', @now)",
            ("@now", NowMillis(DateTimeOffset.UtcNow)));
    }

    // MARK: Snapshot buffer (raw_samples)

    /// <summary>Buffer one snapshot for the next batched insert; drops the oldest entry past the cap.</summary>
    public void Record(SystemSnapshot snapshot)
    {
        lock (_snapshotBuffer)
        {
            _snapshotBuffer.Enqueue(snapshot);
            while (_snapshotBuffer.Count > MaxBuffer)
            {
                _snapshotBuffer.Dequeue();
            }
        }
    }

    /// <summary>Number of snapshots waiting to be inserted.</summary>
    public int BufferedSnapshotCount
    {
        get { lock (_snapshotBuffer) return _snapshotBuffer.Count; }
    }

    /// <summary>
    /// Batch-insert every buffered snapshot into <c>raw_samples</c> in a single
    /// transaction (rolled back whole on any error, so the buffer is only
    /// drained on success). Returns the number of rows inserted.
    /// </summary>
    public async Task<int> FlushSnapshotsAsync(CancellationToken cancellationToken = default)
    {
        SystemSnapshot[] drained;
        lock (_snapshotBuffer)
        {
            if (_snapshotBuffer.Count == 0) return 0;
            drained = _snapshotBuffer.ToArray();
        }

        await _gate.WaitAsync(cancellationToken);
        try
        {
            await using var transaction = await _connection.BeginTransactionAsync(cancellationToken);
            await using (var command = _connection.CreateCommand())
            {
                command.Transaction = (SqliteTransaction)transaction;
                command.CommandText = InsertRawSql;
                BindSnapshotParameters(command);
                foreach (var snapshot in drained)
                {
                    BindSnapshot(command, snapshot);
                    await command.ExecuteNonQueryAsync(cancellationToken);
                }
            }
            await transaction.CommitAsync(cancellationToken);
        }
        finally
        {
            _gate.Release();
        }

        lock (_snapshotBuffer)
        {
            // Only snapshots that were part of the flushed batch leave the
            // ring; comparison is by reference so a value-equal snapshot
            // recorded during the flush is never dropped.
            while (_snapshotBuffer.Count > 0 && ContainsReference(drained, _snapshotBuffer.Peek()))
            {
                _snapshotBuffer.Dequeue();
            }
        }
        return drained.Length;
    }

    private static bool ContainsReference(SystemSnapshot[] snapshots, SystemSnapshot snapshot)
    {
        foreach (var candidate in snapshots)
        {
            if (ReferenceEquals(candidate, snapshot))
            {
                return true;
            }
        }
        return false;
    }

    // MARK: Rollups & retention

    /// <summary>
    /// Recompute 1m rollups from <c>raw_samples</c> and 15m rollups from
    /// <c>rollup_1m</c>. <c>INSERT OR REPLACE</c> makes it idempotent;
    /// buckets at or after <paramref name="now"/> are left out.
    /// </summary>
    public async Task RunRollupsAsync(DateTimeOffset? now = null, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            await BindAndRunAsync(Rollup1mSql, NowMillis(now ?? DateTimeOffset.UtcNow), cancellationToken);
            await BindAndRunAsync(Rollup15mSql, NowMillis(now ?? DateTimeOffset.UtcNow), cancellationToken);
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>
    /// Enforce retention: raw samples older than 24h and rollups older than
    /// 30d are deleted in one transaction, then reclaimed pages are returned
    /// to the file system (<c>auto_vacuum = INCREMENTAL</c>).
    /// </summary>
    public async Task PruneAsync(DateTimeOffset? now = null, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            var nowMs = NowMillis(now ?? DateTimeOffset.UtcNow);
            await using var transaction = await _connection.BeginTransactionAsync(cancellationToken);
            await BindAndRunAsync(
                "DELETE FROM raw_samples WHERE ts_millis < @cutoff",
                nowMs - 86_400_000L,
                cancellationToken,
                (SqliteTransaction)transaction);
            await BindAndRunAsync(
                "DELETE FROM rollup_1m WHERE bucket_start_millis < @cutoff",
                nowMs - 2_592_000_000L,
                cancellationToken,
                (SqliteTransaction)transaction);
            await BindAndRunAsync(
                "DELETE FROM rollup_15m WHERE bucket_start_millis < @cutoff",
                nowMs - 2_592_000_000L,
                cancellationToken,
                (SqliteTransaction)transaction);
            await transaction.CommitAsync(cancellationToken);
            Exec("PRAGMA incremental_vacuum(64);");
        }
        finally
        {
            _gate.Release();
        }
    }

    // MARK: History queries

    /// <summary>
    /// Chart-ready points. <c>1h</c> reads raw samples; <c>24h</c>/<c>7d</c>
    /// read 1m rollups (falling back to raw when empty); <c>30d</c> reads 15m
    /// rollups (falling back to 1m, then raw).
    /// </summary>
    public async Task<IReadOnlyList<HistoryPoint>> QueryHistoryAsync(
        HistoryWindow window,
        DateTimeOffset? now = null,
        CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            var nowMs = NowMillis(now ?? DateTimeOffset.UtcNow);
            var startMs = nowMs - WindowMilliseconds(window);
            return window switch
            {
                HistoryWindow.OneHour => await RawHistoryAsync(startMs, nowMs, cancellationToken),
                HistoryWindow.TwentyFourHours or HistoryWindow.SevenDays
                    => await RollupHistoryWithFallbackAsync("rollup_1m", startMs, nowMs, fallback: null, cancellationToken),
                HistoryWindow.ThirtyDays
                    => await RollupHistoryWithFallbackAsync("rollup_15m", startMs, nowMs, fallback: "rollup_1m", cancellationToken),
                _ => throw new ArgumentOutOfRangeException(nameof(window)),
            };
        }
        finally
        {
            _gate.Release();
        }
    }

    /// <summary>Reconstruct <see cref="SystemSnapshot"/> rows from <c>raw_samples</c>, ascending by time.</summary>
    public async Task<IReadOnlyList<SystemSnapshot>> QueryRawSnapshotsAsync(
        DateTimeOffset since,
        DateTimeOffset? until = null,
        CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            var snapshots = new List<SystemSnapshot>();
            await using var command = _connection.CreateCommand();
            command.CommandText = RawSelectSql;
            command.Parameters.AddWithValue("@since", NowMillis(since));
            command.Parameters.AddWithValue("@until", NowMillis(until ?? DateTimeOffset.UtcNow));
            await using var reader = await command.ExecuteReaderAsync(cancellationToken);
            while (await reader.ReadAsync(cancellationToken))
            {
                snapshots.Add(SnapshotFromReader(reader));
            }
            return snapshots;
        }
        finally
        {
            _gate.Release();
        }
    }

    // MARK: app_config

    public async Task<string?> GetConfigAsync(string key, CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            await using var command = _connection.CreateCommand();
            command.CommandText = "SELECT value FROM app_config WHERE \"key\" = @key";
            command.Parameters.AddWithValue("@key", key);
            return await command.ExecuteScalarAsync(cancellationToken) as string;
        }
        finally
        {
            _gate.Release();
        }
    }

    public async Task SetConfigAsync(
        string key,
        string value,
        DateTimeOffset? now = null,
        CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            await using var command = _connection.CreateCommand();
            command.CommandText =
                "INSERT OR REPLACE INTO app_config (\"key\", value, updated_at_millis) VALUES (@key, @value, @updated)";
            command.Parameters.AddWithValue("@key", key);
            command.Parameters.AddWithValue("@value", value);
            command.Parameters.AddWithValue("@updated", NowMillis(now ?? DateTimeOffset.UtcNow));
            await command.ExecuteNonQueryAsync(cancellationToken);
        }
        finally
        {
            _gate.Release();
        }
    }

    // MARK: Stats

    public async Task<StoreStats> GetStatsAsync(CancellationToken cancellationToken = default)
    {
        await _gate.WaitAsync(cancellationToken);
        try
        {
            return new StoreStats(
                RawCount: await TableCountAsync("raw_samples", cancellationToken),
                Rollup1mCount: await TableCountAsync("rollup_1m", cancellationToken),
                Rollup15mCount: await TableCountAsync("rollup_15m", cancellationToken),
                DatabasePath: _databasePath);
        }
        finally
        {
            _gate.Release();
        }
    }

    // MARK: - Private query helpers

    /// <summary>Raw rows map 1:1 to points (a single sample is its own min/avg/max).</summary>
    private async Task<IReadOnlyList<HistoryPoint>> RawHistoryAsync(
        long startMs, long endMs, CancellationToken cancellationToken)
    {
        var points = new List<HistoryPoint>();
        await using var command = _connection.CreateCommand();
        command.CommandText = """
            SELECT ts_millis, cpu_total_pct, mem_used_bytes, mem_total_bytes,
                   gpu_util_pct, COALESCE(cpu_temp_c, gpu_temp_c),
                   net_rx_bytes_sec, net_tx_bytes_sec
            FROM raw_samples
            WHERE ts_millis >= @start AND ts_millis <= @end
            ORDER BY ts_millis ASC
            """;
        command.Parameters.AddWithValue("@start", startMs);
        command.Parameters.AddWithValue("@end", endMs);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken))
        {
            var cpu = reader.IsDBNull(1) ? 0 : reader.GetDouble(1);
            points.Add(new HistoryPoint(
                TimestampMillis: reader.GetInt64(0),
                CpuAvg: cpu,
                CpuMax: cpu,
                MemoryUsedAvg: (ulong)Math.Max(0, reader.IsDBNull(2) ? 0 : reader.GetDouble(2)),
                MemoryTotalBytes: (ulong)(reader.IsDBNull(3) ? 0 : reader.GetInt64(3)),
                GpuAvg: reader.IsDBNull(4) ? null : reader.GetDouble(4),
                ThermalAvg: reader.IsDBNull(5) ? null : reader.GetDouble(5),
                NetInAvg: reader.IsDBNull(6) ? 0 : reader.GetDouble(6),
                NetOutAvg: reader.IsDBNull(7) ? 0 : reader.GetDouble(7)));
        }
        return points;
    }

    /// <summary>
    /// Rollup buckets map to points; <c>mem_total_bytes</c> is not stored per
    /// rollup, so the latest raw total is used (0 when none exists).
    /// </summary>
    private async Task<IReadOnlyList<HistoryPoint>> RollupHistoryAsync(
        string table, long startMs, long endMs, ulong memoryTotalBytes, CancellationToken cancellationToken)
    {
        var points = new List<HistoryPoint>();
        await using var command = _connection.CreateCommand();
        command.CommandText = $"""
            SELECT bucket_start_millis, cpu_total_pct_avg, cpu_total_pct_max,
                   mem_used_bytes_avg, gpu_util_pct_avg, cpu_temp_c_avg,
                   net_rx_bytes_sec_avg, net_tx_bytes_sec_avg
            FROM {table}
            WHERE bucket_start_millis >= @start AND bucket_start_millis <= @end
            ORDER BY bucket_start_millis ASC
            """;
        command.Parameters.AddWithValue("@start", startMs);
        command.Parameters.AddWithValue("@end", endMs);
        await using var reader = await command.ExecuteReaderAsync(cancellationToken);
        while (await reader.ReadAsync(cancellationToken))
        {
            points.Add(new HistoryPoint(
                TimestampMillis: reader.GetInt64(0),
                CpuAvg: reader.IsDBNull(1) ? 0 : reader.GetDouble(1),
                CpuMax: reader.IsDBNull(2) ? 0 : reader.GetDouble(2),
                MemoryUsedAvg: (ulong)Math.Max(0, reader.IsDBNull(3) ? 0 : reader.GetDouble(3)),
                MemoryTotalBytes: memoryTotalBytes,
                GpuAvg: reader.IsDBNull(4) ? null : reader.GetDouble(4),
                ThermalAvg: reader.IsDBNull(5) ? null : reader.GetDouble(5),
                NetInAvg: reader.IsDBNull(6) ? 0 : reader.GetDouble(6),
                NetOutAvg: reader.IsDBNull(7) ? 0 : reader.GetDouble(7)));
        }
        return points;
    }

    /// <summary>Rollup read with the spec'd fallback chain (e.g. 15m → 1m → raw).</summary>
    private async Task<IReadOnlyList<HistoryPoint>> RollupHistoryWithFallbackAsync(
        string table, long startMs, long endMs, string? fallback, CancellationToken cancellationToken)
    {
        var memoryTotal = await LatestMemoryTotalBytesAsync(cancellationToken);
        var rolled = await RollupHistoryAsync(table, startMs, endMs, memoryTotal, cancellationToken);
        if (rolled.Count > 0) return rolled;
        if (fallback is not null)
        {
            var fromFallback = await RollupHistoryAsync(fallback, startMs, endMs, memoryTotal, cancellationToken);
            if (fromFallback.Count > 0) return fromFallback;
        }
        return await RawHistoryAsync(startMs, endMs, cancellationToken);
    }

    private async Task<ulong> LatestMemoryTotalBytesAsync(CancellationToken cancellationToken)
    {
        await using var command = _connection.CreateCommand();
        command.CommandText =
            "SELECT mem_total_bytes FROM raw_samples WHERE mem_total_bytes IS NOT NULL ORDER BY ts_millis DESC LIMIT 1";
        var result = await command.ExecuteScalarAsync(cancellationToken);
        return result is null or DBNull ? 0 : (ulong)Convert.ToInt64(result);
    }

    private async Task<long> TableCountAsync(string table, CancellationToken cancellationToken)
    {
        await using var command = _connection.CreateCommand();
        command.CommandText = $"SELECT COUNT(*) FROM {table}";
        var result = await command.ExecuteScalarAsync(cancellationToken);
        return result is null or DBNull ? 0 : Convert.ToInt64(result);
    }

    // MARK: Row <-> snapshot mapping

    private static SystemSnapshot SnapshotFromReader(SqliteDataReader reader)
    {
        var gpu = NullableDouble(reader, 6);
        var npu = NullableDouble(reader, 7);
        var cpuTemp = NullableDouble(reader, 8);
        var gpuTemp = NullableDouble(reader, 9);
        var brightness = NullableDouble(reader, 10);
        return new SystemSnapshot(
            Timestamp: DateTimeOffset.FromUnixTimeMilliseconds(reader.GetInt64(0)).ToUniversalTime(),
            Cpu: new CpuMetrics(NullableDouble(reader, 1) ?? 0),
            Memory: new MemoryMetrics(
                TotalBytes: (ulong)reader.GetInt64(2),
                UsedBytes: (ulong)(reader.IsDBNull(3) ? 0 : reader.GetInt64(3)),
                Pressure: PressureFromState(NullableString(reader, 5), NullableDouble(reader, 4))),
            Network: new NetworkThroughput(
                BytesPerSecondIn: (int)(NullableDouble(reader, 11) ?? 0),
                BytesPerSecondOut: (int)(NullableDouble(reader, 12) ?? 0)),
            Gpu: gpu.HasValue ? new GpuMetrics(gpu.Value) : null,
            Npu: npu.HasValue ? new NpuMetrics(npu.Value) : null,
            Thermal: ThermalReadingFrom(cpuTemp, gpuTemp),
            Brightness: brightness.HasValue ? new DisplayBrightness(brightness.Value / 100.0) : null);
    }

    /// <summary><c>thermal_state</c> carries the exact enum raw value; the percent reverse mapping is only a fallback.</summary>
    private static MemoryPressure PressureFromState(string? state, double? percent)
    {
        if (state is not null &&
            Enum.TryParse(state, ignoreCase: false, out MemoryPressure parsed) &&
            Enum.IsDefined(parsed))
        {
            return parsed;
        }
        if (percent is not { } value) return MemoryPressure.Nominal;
        if (value < 45) return MemoryPressure.Nominal;
        if (value < 80) return MemoryPressure.Warning;
        return MemoryPressure.Critical;
    }

    private static ThermalReading? ThermalReadingFrom(double? cpu, double? gpu) =>
        cpu.HasValue ? new ThermalReading("CPU", cpu.Value)
        : gpu.HasValue ? new ThermalReading("GPU", gpu.Value)
        : null;

    // MARK: Snapshot -> raw_samples column mapping (mirrors macOS bind())

    private static void BindSnapshotParameters(SqliteCommand command)
    {
        foreach (var name in new[]
        {
            "@ts_millis", "@cpu_total_pct", "@cpu_user_pct", "@cpu_system_pct", "@load_avg_1m",
            "@mem_total_bytes", "@mem_used_bytes", "@mem_available_bytes", "@swap_used_bytes", "@mem_pressure_pct",
            "@gpu_util_pct", "@npu_util_pct", "@npu_power_mw",
            "@cpu_temp_c", "@gpu_temp_c", "@thermal_state", "@brightness_pct",
            "@net_rx_bytes_sec", "@net_tx_bytes_sec", "@availability_mask",
        })
        {
            command.Parameters.Add(new SqliteParameter(name, null));
        }
    }

    private static void BindSnapshot(SqliteCommand command, SystemSnapshot snapshot)
    {
        var thermal = ThermalColumnsFor(snapshot.Thermal);
        Set(command, "@ts_millis", NowMillis(snapshot.Timestamp));
        Set(command, "@cpu_total_pct", snapshot.Cpu.UsagePercent);
        Set(command, "@cpu_user_pct", null);        // not modeled in v1 snapshots
        Set(command, "@cpu_system_pct", null);      // not modeled in v1 snapshots
        Set(command, "@load_avg_1m", null);        // pending cross-platform decision
        Set(command, "@mem_total_bytes", (long)snapshot.Memory.TotalBytes);
        Set(command, "@mem_used_bytes", (long)snapshot.Memory.UsedBytes);
        Set(command, "@mem_available_bytes", null); // derivable, kept NULL per schema
        Set(command, "@swap_used_bytes", null);     // not modeled in v1 snapshots
        Set(command, "@mem_pressure_pct", PressurePercent(snapshot.Memory.Pressure));
        Set(command, "@gpu_util_pct", snapshot.Gpu?.UsagePercent);
        Set(command, "@npu_util_pct", snapshot.Npu?.UsagePercent);
        Set(command, "@npu_power_mw", null);         // pending privileged-sensor validation
        Set(command, "@cpu_temp_c", thermal.cpu);
        Set(command, "@gpu_temp_c", thermal.gpu);
        // v1.sql: thermal_state mirrors MemoryMetrics.Pressure so the enum
        // round-trips losslessly through raw_samples.
        Set(command, "@thermal_state", snapshot.Memory.Pressure.ToString().ToLowerInvariant());
        Set(command, "@brightness_pct", snapshot.Brightness is { } brightness ? brightness.Level * 100 : null);
        Set(command, "@net_rx_bytes_sec", (double)snapshot.Network.BytesPerSecondIn);
        Set(command, "@net_tx_bytes_sec", (double)snapshot.Network.BytesPerSecondOut);
        Set(command, "@availability_mask", AvailabilityMaskFor(snapshot));
    }

    /// <summary>"GPU"-named sensors land in <c>gpu_temp_c</c>; everything else in <c>cpu_temp_c</c>.</summary>
    private static (double? cpu, double? gpu) ThermalColumnsFor(ThermalReading? reading)
    {
        if (reading is null) return (null, null);
        return reading.Sensor.Contains("GPU", StringComparison.OrdinalIgnoreCase)
            ? (null, reading.Celsius)
            : (reading.Celsius, null);
    }

    /// <summary>Nominal = 25.0, warning = 65.0, critical = 95.0 (v1.sql contract).</summary>
    private static double PressurePercent(MemoryPressure pressure) => pressure switch
    {
        MemoryPressure.Nominal => 25.0,
        MemoryPressure.Warning => 65.0,
        MemoryPressure.Critical => 95.0,
        _ => 25.0,
    };

    /// <summary>
    /// Bit assignments (v1.sql): 0=cpu, 1=ram, 2=gpu, 3=npu, 4=thermals,
    /// 5=brightness, 6=network. CPU/RAM/network are always present in a
    /// <see cref="SystemSnapshot"/>; the rest only when the domain reported.
    /// </summary>
    private static long AvailabilityMaskFor(SystemSnapshot snapshot)
    {
        long mask = (1 << 0) | (1 << 1) | (1 << 6);
        if (snapshot.Gpu is not null) mask |= 1 << 2;
        if (snapshot.Npu is not null) mask |= 1 << 3;
        if (snapshot.Thermal is not null) mask |= 1 << 4;
        if (snapshot.Brightness is not null) mask |= 1 << 5;
        return mask;
    }

    // MARK: - SQLite plumbing

    private static void Set(SqliteCommand command, string name, object? value) =>
        command.Parameters[name].Value = value is null ? DBNull.Value : value;

    private static long NowMillis(DateTimeOffset date) =>
        date.ToUnixTimeMilliseconds();

    private static long WindowMilliseconds(HistoryWindow window) => window switch
    {
        HistoryWindow.OneHour => 3_600_000L,
        HistoryWindow.TwentyFourHours => 86_400_000L,
        HistoryWindow.SevenDays => 604_800_000L,
        HistoryWindow.ThirtyDays => 2_592_000_000L,
        _ => throw new ArgumentOutOfRangeException(nameof(window)),
    };

    private static double? NullableDouble(SqliteDataReader reader, int index) =>
        reader.IsDBNull(index) ? null : reader.GetDouble(index);

    private static string? NullableString(SqliteDataReader reader, int index) =>
        reader.IsDBNull(index) ? null : reader.GetString(index);

    private void Exec(string sql, params (string Name, object? Value)[] parameters)
    {
        using var command = _connection.CreateCommand();
        command.CommandText = sql;
        foreach (var (name, value) in parameters)
        {
            command.Parameters.AddWithValue(name, value ?? DBNull.Value);
        }
        command.ExecuteNonQuery();
    }

    private async Task BindAndRunAsync(
        string sql, long value, CancellationToken cancellationToken, SqliteTransaction? transaction = null)
    {
        await using var command = _connection.CreateCommand();
        command.Transaction = transaction;
        command.CommandText = sql;
        command.Parameters.AddWithValue("@now", value);
        await command.ExecuteNonQueryAsync(cancellationToken);
    }

    // MARK: Disposal

    public async ValueTask DisposeAsync()
    {
        if (_disposed) return;
        _disposed = true;
        await _gate.WaitAsync();
        try
        {
            await _connection.DisposeAsync();
        }
        finally
        {
            _gate.Release();
        }
        _gate.Dispose();
    }
}
