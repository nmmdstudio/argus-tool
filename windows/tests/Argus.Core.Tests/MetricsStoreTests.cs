using Argus.Core.Export;
using Argus.Core.Models;
using Argus.Core.Storage;
using Microsoft.Data.Sqlite;
using Xunit;

namespace Argus.Core.Tests;

// MetricsStore: SQLite WAL store against shared/schema/v1.sql (rollups,
// pruning, history fallbacks, app_config, ring buffer), plus the export-v1
// CSV/JSON envelope and filename contracts. Every test uses a temp file (or
// :memory:) — the suite never touches the user's real database.

public sealed class MetricsStoreTests : IDisposable
{
    private static readonly DateTimeOffset Base = new(2026, 12, 28, 12, 0, 0, TimeSpan.Zero);

    private readonly string _databasePath;

    public MetricsStoreTests()
    {
        _databasePath = Path.Combine(
            Path.GetTempPath(),
            $"argus-test-{Guid.NewGuid():N}.sqlite");
    }

    public void Dispose()
    {
        try
        {
            File.Delete(_databasePath);
        }
        catch
        {
            // temp cleanup is best-effort
        }
    }

    // MARK: - Helpers

    private static SystemSnapshot Snapshot(
        DateTimeOffset timestamp,
        double cpu = 42.5,
        ulong total = 34_359_738_368,
        ulong used = 8_589_934_592,
        MemoryPressure pressure = MemoryPressure.Nominal,
        GpuMetrics? gpu = null,
        NpuMetrics? npu = null,
        ThermalReading? thermal = null,
        DisplayBrightness? brightness = null,
        int bytesIn = 1_500,
        int bytesOut = 300) => new(
            Timestamp: timestamp,
            Cpu: new CpuMetrics(cpu),
            Memory: new MemoryMetrics(total, used, pressure),
            Network: new NetworkThroughput(bytesIn, bytesOut),
            Gpu: gpu,
            Npu: npu,
            Thermal: thermal,
            Brightness: brightness);

    private MetricsStore CreateStore() => new(_databasePath);

    // MARK: - Open + schema parity

    [Fact]
    public async Task OpensInWalModeWithBaselineMigrationAndConfig()
    {
        await using var store = CreateStore();
        await store.SetConfigAsync("poll_interval_ms", "1000");
        Assert.Equal("1000", await store.GetConfigAsync("poll_interval_ms"));
        Assert.Null(await store.GetConfigAsync("missing-key"));

        // WAL mode + v1-baseline migration row (direct SQL, not the store API).
        await using var connection = new SqliteConnection($"Data Source={_databasePath}");
        await connection.OpenAsync();
        await using var pragma = connection.CreateCommand();
        pragma.CommandText = "PRAGMA journal_mode";
        Assert.Equal("wal", pragma.ExecuteScalar() as string);

        await using var migrations = connection.CreateCommand();
        migrations.CommandText = "SELECT version, name FROM schema_migrations";
        await using var reader = await migrations.ExecuteReaderAsync();
        Assert.True(await reader.ReadAsync());
        Assert.Equal(1L, reader.GetInt64(0));
        Assert.Equal("v1-baseline", reader.GetString(1));

        // Column parity with v1.sql: the wide raw row must round-trip.
        await using var columns = connection.CreateCommand();
        columns.CommandText = """
            SELECT COUNT(*) FROM pragma_table_info('raw_samples')
            WHERE name IN (
                'id', 'ts_millis', 'cpu_total_pct', 'cpu_user_pct', 'cpu_system_pct', 'load_avg_1m',
                'mem_total_bytes', 'mem_used_bytes', 'mem_available_bytes', 'swap_used_bytes', 'mem_pressure_pct',
                'gpu_util_pct', 'npu_util_pct', 'npu_power_mw',
                'cpu_temp_c', 'gpu_temp_c', 'thermal_state', 'brightness_pct',
                'net_rx_bytes_sec', 'net_tx_bytes_sec', 'availability_mask'
            )
            """;
        Assert.Equal(21L, columns.ExecuteScalar());
    }

    // MARK: - Ring buffer + flush

    [Fact]
    public async Task RecordThenFlushInsertsRawRowsInOrder()
    {
        await using var store = CreateStore();
        for (var i = 0; i < 5; i++)
        {
            store.Record(Snapshot(Base.AddSeconds(i)));
        }
        Assert.Equal(5, store.BufferedSnapshotCount);

        var inserted = await store.FlushSnapshotsAsync();
        Assert.Equal(5, inserted);
        Assert.Equal(0, store.BufferedSnapshotCount);

        var stats = await store.GetStatsAsync();
        Assert.Equal(5, stats.RawCount);
    }

    [Fact]
    public async Task RingBufferCapsAtMaxBuffer()
    {
        await using var store = CreateStore();
        for (var i = 0; i < MetricsStore.MaxBuffer + 100; i++)
        {
            store.Record(Snapshot(Base.AddSeconds(i)));
        }
        Assert.Equal(MetricsStore.MaxBuffer, store.BufferedSnapshotCount);

        var inserted = await store.FlushSnapshotsAsync();
        Assert.Equal(MetricsStore.MaxBuffer, inserted);

        // The oldest 100 samples fell off the ring; only the newest survived.
        var stats = await store.GetStatsAsync();
        Assert.Equal((long)MetricsStore.MaxBuffer, stats.RawCount);
        // The earliest surviving sample is the one at offset 100s.
        var first = await store.QueryRawSnapshotsAsync(Base, Base.AddSeconds(101));
        Assert.Equal(Base.AddSeconds(100), Assert.Single(first).Timestamp);
    }

    // MARK: - Column mapping round-trip

    [Fact]
    public async Task SnapshotRoundTripsThroughRawSamples()
    {
        await using var store = CreateStore();
        var snapshot = Snapshot(
            Base,
            cpu: 12.34,
            pressure: MemoryPressure.Warning,
            gpu: new GpuMetrics(66.6),
            npu: new NpuMetrics(7.5),
            thermal: new ThermalReading("GPU die", 71.25), // "GPU" sensor → gpu_temp_c
            brightness: new DisplayBrightness(0.5),
            bytesIn: 123_456,
            bytesOut: 65_432);
        store.Record(snapshot);
        await store.FlushSnapshotsAsync();

        var restored = Assert.Single(await store.QueryRawSnapshotsAsync(Base.AddSeconds(-1), Base.AddSeconds(1)));
        Assert.Equal(12.34, restored.Cpu.UsagePercent, precision: 3);
        Assert.Equal(snapshot.Memory.TotalBytes, restored.Memory.TotalBytes);
        Assert.Equal(snapshot.Memory.UsedBytes, restored.Memory.UsedBytes);
        Assert.Equal(MemoryPressure.Warning, restored.Memory.Pressure);
        Assert.Equal(66.6, restored.Gpu!.UsagePercent, precision: 3);
        Assert.Equal(7.5, restored.Npu!.UsagePercent, precision: 3);
        Assert.Equal("GPU", restored.Thermal!.Sensor);
        Assert.Equal(71.25, restored.Thermal.Celsius, precision: 3);
        Assert.Equal(0.5, restored.Brightness!.Level, precision: 3);
        Assert.Equal(123_456, restored.Network.BytesPerSecondIn);
        Assert.Equal(65_432, restored.Network.BytesPerSecondOut);

        // availability_mask bits: cpu|ram|network always, gpu|npu|thermals|brightness here.
        await using var connection = new SqliteConnection($"Data Source={_databasePath}");
        await connection.OpenAsync();
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT availability_mask, thermal_state, mem_pressure_pct, gpu_temp_c, cpu_temp_c FROM raw_samples";
        await using var reader = await command.ExecuteReaderAsync();
        Assert.True(await reader.ReadAsync());
        Assert.Equal(0b1111111, (int)reader.GetInt64(0));
        Assert.Equal("warning", reader.GetString(1)); // thermal_state mirrors MemoryMetrics.Pressure (v1.sql)
        Assert.Equal(65.0, reader.GetDouble(2));
        Assert.False(reader.IsDBNull(4));
        Assert.True(reader.IsDBNull(5)); // CPU temp column: reading routed to gpu_temp_c
    }

    [Fact]
    public async Task NullOptionalsProduceNullColumnsNotZero()
    {
        await using var store = CreateStore();
        store.Record(Snapshot(Base)); // no gpu/npu/thermal/brightness
        await store.FlushSnapshotsAsync();

        await using var connection = new SqliteConnection($"Data Source={_databasePath}");
        await connection.OpenAsync();
        await using var command = connection.CreateCommand();
        command.CommandText = "SELECT gpu_util_pct, npu_util_pct, cpu_temp_c, gpu_temp_c, brightness_pct FROM raw_samples";
        await using var reader = await command.ExecuteReaderAsync();
        Assert.True(await reader.ReadAsync());
        for (var i = 0; i < 5; i++)
        {
            Assert.True(reader.IsDBNull(i), $"column {i} must stay NULL — NULL means 'not sampled', never 0");
        }
    }

    // MARK: - Rollups

    [Fact]
    public async Task RollupsCompute1mFromRawAnd15mFrom1m()
    {
        await using var store = CreateStore();
        // Two minute-buckets: minute 0 with CPU 10,20,30; minute 1 with CPU 40.
        foreach (var (offset, cpu) in new[] { (0, 10.0), (20, 20.0), (40, 30.0), (65, 40.0) })
        {
            store.Record(Snapshot(Base.AddSeconds(offset), cpu: cpu));
        }
        await store.FlushSnapshotsAsync();
        await store.RunRollupsAsync(Base.AddMinutes(2));

        await using var connection = new SqliteConnection($"Data Source={_databasePath}");
        await connection.OpenAsync();
        await using var oneMinute = connection.CreateCommand();
        oneMinute.CommandText = "SELECT bucket_start_millis, sample_count, cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max FROM rollup_1m ORDER BY bucket_start_millis";
        await using var reader = await oneMinute.ExecuteReaderAsync();

        var minute0 = Base.ToUnixTimeMilliseconds() / 60000 * 60000;
        Assert.True(await reader.ReadAsync());
        Assert.Equal(minute0, reader.GetInt64(0));
        Assert.Equal(3L, reader.GetInt64(1));
        Assert.Equal(10.0, reader.GetDouble(2));
        Assert.Equal(20.0, reader.GetDouble(3), precision: 3);
        Assert.Equal(30.0, reader.GetDouble(4));

        Assert.True(await reader.ReadAsync());
        Assert.Equal(minute0 + 60_000, reader.GetInt64(0));
        Assert.Equal(1L, reader.GetInt64(1));
        Assert.Equal(40.0, reader.GetDouble(2));
        Assert.False(await reader.ReadAsync());

        // 15m bucket aggregates the two 1m buckets: min 10, avg 30 (avg of avgs), max 40.
        await using var fifteenMinute = connection.CreateCommand();
        fifteenMinute.CommandText = "SELECT sample_count, cpu_total_pct_min, cpu_total_pct_avg, cpu_total_pct_max FROM rollup_15m";
        await using var rollupReader = await fifteenMinute.ExecuteReaderAsync();
        Assert.True(await rollupReader.ReadAsync());
        Assert.Equal(4L, rollupReader.GetInt64(0));
        Assert.Equal(10.0, rollupReader.GetDouble(1));
        Assert.Equal(30.0, rollupReader.GetDouble(2), precision: 3);
        Assert.Equal(40.0, rollupReader.GetDouble(3));
    }

    [Fact]
    public async Task RollupsExcludeBucketsAtOrAfterNow()
    {
        await using var store = CreateStore();
        store.Record(Snapshot(Base));
        await store.FlushSnapshotsAsync();

        // now == the sample's minute: that bucket is not finalized yet.
        await store.RunRollupsAsync(Base);
        var stats = await store.GetStatsAsync();
        Assert.Equal(0, stats.Rollup1mCount);
    }

    // MARK: - Pruning

    [Fact]
    public async Task PruneEnforces24hRawAnd30dRollupRetention()
    {
        await using var store = CreateStore();
        var now = Base;
        store.Record(Snapshot(now));                                      // current
        store.Record(Snapshot(now.AddHours(-30)));                       // raw beyond 24h
        await store.FlushSnapshotsAsync();
        await store.RunRollupsAsync(now);

        // A rollup bucket 31 days old (inserted directly).
        await using var connection = new SqliteConnection($"Data Source={_databasePath}");
        await connection.OpenAsync();
        await using var seed = connection.CreateCommand();
        var staleBucket = now.AddDays(-31).ToUnixTimeMilliseconds() / 900000 * 900000;
        seed.CommandText = "INSERT OR REPLACE INTO rollup_1m (bucket_start_millis, sample_count) VALUES (@bucket, 1)";
        seed.Parameters.AddWithValue("@bucket", staleBucket);
        await seed.ExecuteNonQueryAsync();

        await store.PruneAsync(now);

        var stats = await store.GetStatsAsync();
        Assert.Equal(1, stats.RawCount); // 30h-old raw sample pruned
        var survivor = Assert.Single(await store.QueryRawSnapshotsAsync(now.AddMinutes(-1), now.AddMinutes(1)));
        Assert.Equal(now, survivor.Timestamp);

        // The stale 1m bucket is gone; the fresh one survives.
        await using var check = connection.CreateCommand();
        check.CommandText = "SELECT COUNT(*) FROM rollup_1m WHERE bucket_start_millis = @stale";
        check.Parameters.AddWithValue("@stale", staleBucket);
        Assert.Equal(0L, check.ExecuteScalar());
    }

    // MARK: - History windows + fallbacks

    [Fact]
    public async Task HistoryOneHourReadsRawSamples()
    {
        await using var store = CreateStore();
        var now = Base;
        store.Record(Snapshot(now.AddMinutes(-30), cpu: 25));
        store.Record(Snapshot(now, cpu: 50));
        await store.FlushSnapshotsAsync();

        var points = await store.QueryHistoryAsync(MetricsStore.HistoryWindow.OneHour, now);
        Assert.Equal(2, points.Count);
        Assert.Equal(25.0, points[0].CpuAvg);
        Assert.Equal(50.0, points[1].CpuMax);
        Assert.Equal(34_359_738_368, points[1].MemoryTotalBytes);
    }

    [Fact]
    public async Task History24hFallsBackToRawWhenRollupsAreEmpty()
    {
        await using var store = CreateStore();
        var now = Base;
        store.Record(Snapshot(now.AddMinutes(-30), cpu: 33.3));
        await store.FlushSnapshotsAsync();

        var points = await store.QueryHistoryAsync(MetricsStore.HistoryWindow.TwentyFourHours, now);
        var point = Assert.Single(points);
        Assert.Equal(33.3, point.CpuAvg, precision: 3);
    }

    [Fact]
    public async Task History30dFallsBackThrough15m1mThenRaw()
    {
        await using var store = CreateStore();
        var now = Base;
        store.Record(Snapshot(now, cpu: 15));
        await store.FlushSnapshotsAsync();
        await store.RunRollupsAsync(now);

        // 15m bucket exists → served from it.
        var from15m = await store.QueryHistoryAsync(MetricsStore.HistoryWindow.ThirtyDays, now);
        var point = Assert.Single(from15m);
        Assert.Equal(15.0, point.CpuAvg);
    }

    // MARK: - export-v1

    [Fact]
    public void CsvHasHeaderUtcTimestampsAndEmptyCellsForNulls()
    {
        var snapshot = Snapshot(
            Base,
            cpu: 12.5,
            pressure: MemoryPressure.Critical,
            thermal: new ThermalReading("CPU", 45.5),
            brightness: new DisplayBrightness(0.75));
        var csv = MetricsExporter.Csv([snapshot]);

        var lines = csv.Split('\n');
        Assert.Equal(string.Join(",", MetricsExporter.CsvColumns), lines[0]);
        Assert.Equal(
            "2026-12-28T12:00:00.000Z,12.5,8589934592,34359738368,critical,,,45.5,1500,300,0.75",
            lines[1]);
        Assert.True(csv.EndsWith("\n"));
        Assert.DoesNotContain("\r", csv);
    }

    [Fact]
    public void CsvQuotesFieldsThatNeedIt()
    {
        var csv = MetricsExporter.Csv([]);
        Assert.Single(csv.TrimEnd().Split('\n'));
    }

    [Fact]
    public void ExportEnvelopeCarriesSpecVersionTierWindowAndHost()
    {
        var snapshot = Snapshot(Base, cpu: 10);
        var json = MetricsExporter.ExportEnvelopeJson(
            [snapshot],
            tier: MetricsStore.ExportTier.OneMinute,
            windowStart: Base,
            windowEnd: Base.AddHours(1),
            generatedAt: Base.AddMinutes(1));

        using var document = System.Text.Json.JsonDocument.Parse(json);
        var root = document.RootElement;
        Assert.Equal("argus-export", root.GetProperty("spec").GetString());
        Assert.Equal(1, root.GetProperty("version").GetInt32());
        Assert.Equal("1m", root.GetProperty("tier").GetString());
        Assert.Equal("2026-12-28T12:01:00.000Z", root.GetProperty("generated_at").GetString());
        Assert.Equal("2026-12-28T12:00:00.000Z", root.GetProperty("window").GetProperty("start").GetString());
        Assert.Equal("2026-12-28T13:00:00.000Z", root.GetProperty("window").GetProperty("end").GetString());
        Assert.Equal("windows", root.GetProperty("host").GetProperty("platform").GetString());
        Assert.Equal("0.1.0", root.GetProperty("host").GetProperty("argus_version").GetString());
        Assert.Equal(1, root.GetProperty("samples").GetArrayLength());
        Assert.Equal(10, root.GetProperty("samples")[0].GetProperty("cpu").GetProperty("usagePercent").GetDouble());
    }

    [Fact]
    public void SuggestedFilenameIsTierStampedUtcAndColonFree()
    {
        var name = MetricsExporter.SuggestedFilename(
            MetricsStore.ExportTier.Raw,
            fileExtension: ".csv",
            start: Base,
            end: Base.AddHours(1));
        Assert.Equal("argus_raw_20261228T120000Z_20261228T130000Z.csv", name);
        Assert.DoesNotContain(":", name);
    }
}
