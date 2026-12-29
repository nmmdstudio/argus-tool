import ArgusShared
import Foundation

/// Benchmark comparison and long-term trend analytics (ROADMAP M6, Phase 3 —
/// "benchmark comparison & long-term trend views", Pro tier).
///
/// Pure functions over `SystemSnapshot`s or persisted `MetricsStore.HistoryPoint`
/// windows: summarize a run (avg/p95/max CPU, memory avg/peak, GPU, thermal
/// peak, network, duration), compare a candidate against a baseline with
/// tolerance-based verdicts, and compute OLS trend slopes. Runs serialize to
/// ISO-8601 JSON for storage in `MetricsStore` under `configStorageKey`.

// MARK: - Run & metrics

/// Aggregate statistics for one benchmark run.
public struct BenchmarkMetrics: Sendable, Equatable, Codable {
    public let cpuAvg: Double
    /// Nearest-rank 95th percentile of CPU% across the run's samples.
    public let cpuP95: Double
    public let cpuMax: Double
    public let memoryAvgBytes: UInt64
    public let memoryPeakBytes: UInt64
    /// Mean GPU% over the samples that actually reported GPU — `nil` when the
    /// sensor never reported (never `0`).
    public let gpuAvg: Double?
    /// Hottest thermal reading in °C — `nil` when no thermal samples exist.
    public let thermalPeakC: Double?
    public let netInAvgBytesPerSec: Double
    public let netOutAvgBytesPerSec: Double
    /// Wall-clock span from the first to the last sample.
    public let durationSeconds: TimeInterval

    public init(
        cpuAvg: Double,
        cpuP95: Double,
        cpuMax: Double,
        memoryAvgBytes: UInt64,
        memoryPeakBytes: UInt64,
        gpuAvg: Double?,
        thermalPeakC: Double?,
        netInAvgBytesPerSec: Double,
        netOutAvgBytesPerSec: Double,
        durationSeconds: TimeInterval
    ) {
        self.cpuAvg = cpuAvg
        self.cpuP95 = cpuP95
        self.cpuMax = cpuMax
        self.memoryAvgBytes = memoryAvgBytes
        self.memoryPeakBytes = memoryPeakBytes
        self.gpuAvg = gpuAvg
        self.thermalPeakC = thermalPeakC
        self.netInAvgBytesPerSec = netInAvgBytesPerSec
        self.netOutAvgBytesPerSec = netOutAvgBytesPerSec
        self.durationSeconds = durationSeconds
    }
}

/// One recorded benchmark: a named time range plus its aggregate metrics.
public struct BenchmarkRun: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    public let name: String
    public let startedAt: Date
    public let endedAt: Date
    public let sampleCount: Int
    public let metrics: BenchmarkMetrics

    public init(
        id: UUID = UUID(),
        name: String,
        startedAt: Date,
        endedAt: Date,
        sampleCount: Int,
        metrics: BenchmarkMetrics
    ) {
        self.id = id
        self.name = name
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.sampleCount = sampleCount
        self.metrics = metrics
    }
}

// MARK: - Comparison

public enum BenchmarkVerdict: String, Sendable, Equatable, Codable {
    case improved, regressed, neutral
}

/// Candidate-vs-baseline comparison. Deltas are `candidate - baseline`;
/// percentages are relative to the baseline (0 when the baseline is 0, so an
/// all-zero baseline never fabricates an infinite regression).
public struct BenchmarkDelta: Sendable, Equatable {
    public let baseline: BenchmarkRun
    public let candidate: BenchmarkRun
    public let cpuAvgDeltaPct: Double
    public let cpuP95DeltaPct: Double
    public let cpuMaxDeltaPct: Double
    public let memoryPeakDeltaBytes: Int64
    public let memoryPeakDeltaPct: Double
    /// `candidate - baseline` in °C; `nil` when either run lacks thermal data.
    public let thermalPeakDeltaC: Double?
    public let netInAvgDeltaBytesPerSec: Double
    public let netOutAvgDeltaBytesPerSec: Double
    public let verdict: BenchmarkVerdict

    public init(
        baseline: BenchmarkRun,
        candidate: BenchmarkRun,
        cpuAvgDeltaPct: Double,
        cpuP95DeltaPct: Double,
        cpuMaxDeltaPct: Double,
        memoryPeakDeltaBytes: Int64,
        memoryPeakDeltaPct: Double,
        thermalPeakDeltaC: Double?,
        netInAvgDeltaBytesPerSec: Double,
        netOutAvgDeltaBytesPerSec: Double,
        verdict: BenchmarkVerdict
    ) {
        self.baseline = baseline
        self.candidate = candidate
        self.cpuAvgDeltaPct = cpuAvgDeltaPct
        self.cpuP95DeltaPct = cpuP95DeltaPct
        self.cpuMaxDeltaPct = cpuMaxDeltaPct
        self.memoryPeakDeltaBytes = memoryPeakDeltaBytes
        self.memoryPeakDeltaPct = memoryPeakDeltaPct
        self.thermalPeakDeltaC = thermalPeakDeltaC
        self.netInAvgDeltaBytesPerSec = netInAvgDeltaBytesPerSec
        self.netOutAvgDeltaBytesPerSec = netOutAvgDeltaBytesPerSec
        self.verdict = verdict
    }
}

// MARK: - Trend

/// Long-term trend summary for one history window.
public struct TrendSummary: Sendable, Equatable {
    public let windowLabel: String
    public let bucketCount: Int
    public let cpuAvg: Double
    public let cpuMax: Double
    /// OLS linear-regression slope of `cpuAvg`, in percentage-points per hour
    /// (0.0 for single buckets or zero-span windows).
    public let cpuSlopePerHour: Double
    public let memoryAvgBytes: UInt64
    public let memoryPeakBytes: UInt64
    public let thermalPeakC: Double?
    public let netInAvg: Double
    public let netOutAvg: Double

    public init(
        windowLabel: String,
        bucketCount: Int,
        cpuAvg: Double,
        cpuMax: Double,
        cpuSlopePerHour: Double,
        memoryAvgBytes: UInt64,
        memoryPeakBytes: UInt64,
        thermalPeakC: Double?,
        netInAvg: Double,
        netOutAvg: Double
    ) {
        self.windowLabel = windowLabel
        self.bucketCount = bucketCount
        self.cpuAvg = cpuAvg
        self.cpuMax = cpuMax
        self.cpuSlopePerHour = cpuSlopePerHour
        self.memoryAvgBytes = memoryAvgBytes
        self.memoryPeakBytes = memoryPeakBytes
        self.thermalPeakC = thermalPeakC
        self.netInAvg = netInAvg
        self.netOutAvg = netOutAvg
    }
}

// MARK: - Analyzer

public enum BenchmarkAnalyzer {
    /// `app_config` key the encoded `[BenchmarkRun]` list persists under.
    public static let configStorageKey = "saved_benchmarks_v1"

    // -- Summaries -----------------------------------------------------------

    /// Summarize live `SystemSnapshot`s (a benchmark run captured by the
    /// collector bus). Returns `nil` for an empty sample set.
    public static func summarize(
        name: String,
        snapshots: [SystemSnapshot],
        id: UUID = UUID()
    ) -> BenchmarkRun? {
        guard !snapshots.isEmpty else { return nil }
        let ordered = snapshots.sorted { $0.timestamp < $1.timestamp }

        let cpuValues = ordered.map(\.cpu.usagePercent)
        let usedBytes = ordered.map(\.memory.usedBytes)
        let gpuValues = ordered.compactMap { $0.gpu?.usagePercent }
        let thermalValues = ordered.compactMap { $0.thermal?.celsius }

        guard let first = ordered.first, let last = ordered.last else { return nil }
        return BenchmarkRun(
            id: id,
            name: name,
            startedAt: first.timestamp,
            endedAt: last.timestamp,
            sampleCount: ordered.count,
            metrics: BenchmarkMetrics(
                cpuAvg: mean(cpuValues),
                cpuP95: nearestRankP95(cpuValues),
                cpuMax: cpuValues.max() ?? 0,
                memoryAvgBytes: meanBytes(usedBytes),
                memoryPeakBytes: usedBytes.max() ?? 0,
                gpuAvg: gpuValues.isEmpty ? nil : mean(gpuValues),
                thermalPeakC: thermalValues.max(),
                netInAvgBytesPerSec: mean(ordered.map { Double($0.network.bytesPerSecondIn) }),
                netOutAvgBytesPerSec: mean(ordered.map { Double($0.network.bytesPerSecondOut) }),
                durationSeconds: last.timestamp.timeIntervalSince(first.timestamp)
            )
        )
    }

    /// Summarize a persisted history window (`MetricsStore.queryHistory`) into
    /// a comparable `BenchmarkRun`. Returns `nil` for an empty window.
    public static func summarize(
        name: String,
        historyPoints: [MetricsStore.HistoryPoint],
        id: UUID = UUID()
    ) -> BenchmarkRun? {
        guard !historyPoints.isEmpty else { return nil }
        let ordered = historyPoints.sorted { $0.timestampMillis < $1.timestampMillis }

        let cpuAverages = ordered.map(\.cpuAvg)
        let usedBytes = ordered.map(\.memoryUsedAvg)
        let gpuAverages = ordered.compactMap(\.gpuAvg)
        let thermalValues = ordered.compactMap(\.thermalAvg)

        guard let first = ordered.first, let last = ordered.last else { return nil }
        return BenchmarkRun(
            id: id,
            name: name,
            startedAt: first.timestamp,
            endedAt: last.timestamp,
            sampleCount: ordered.count,
            metrics: BenchmarkMetrics(
                cpuAvg: mean(cpuAverages),
                cpuP95: nearestRankP95(cpuAverages),
                cpuMax: ordered.map(\.cpuMax).max() ?? 0,
                memoryAvgBytes: meanBytes(usedBytes),
                memoryPeakBytes: usedBytes.max() ?? 0,
                gpuAvg: gpuAverages.isEmpty ? nil : mean(gpuAverages),
                thermalPeakC: thermalValues.max(),
                netInAvgBytesPerSec: mean(ordered.map(\.netInAvg)),
                netOutAvgBytesPerSec: mean(ordered.map(\.netOutAvg)),
                durationSeconds: Double(last.timestampMillis - first.timestampMillis) / 1000.0
            )
        )
    }

    // -- Comparison -----------------------------------------------------------

    /// Compare a candidate run against a baseline. Regression/improvement
    /// verdicts are driven by `cpuAvg` and `memoryPeak` relative deltas vs the
    /// tolerances; everything else is reported without gating the verdict.
    public static func compare(
        baseline: BenchmarkRun,
        candidate: BenchmarkRun,
        cpuTolerancePct: Double = 2.0,
        memoryTolerancePct: Double = 3.0
    ) -> BenchmarkDelta {
        let cpuAvgDeltaPct = relativePct(candidate.metrics.cpuAvg, baseline: baseline.metrics.cpuAvg)
        let cpuP95DeltaPct = relativePct(candidate.metrics.cpuP95, baseline: baseline.metrics.cpuP95)
        let cpuMaxDeltaPct = relativePct(candidate.metrics.cpuMax, baseline: baseline.metrics.cpuMax)
        let memoryPeakDeltaPct = relativePct(
            Double(candidate.metrics.memoryPeakBytes),
            baseline: Double(baseline.metrics.memoryPeakBytes)
        )

        let thermalDelta: Double?
        if let base = baseline.metrics.thermalPeakC, let candidatePeak = candidate.metrics.thermalPeakC {
            thermalDelta = candidatePeak - base
        } else {
            thermalDelta = nil
        }

        let verdict: BenchmarkVerdict
        if cpuAvgDeltaPct > cpuTolerancePct || memoryPeakDeltaPct > memoryTolerancePct {
            verdict = .regressed
        } else if cpuAvgDeltaPct < -cpuTolerancePct || memoryPeakDeltaPct < -memoryTolerancePct {
            verdict = .improved
        } else {
            verdict = .neutral
        }

        return BenchmarkDelta(
            baseline: baseline,
            candidate: candidate,
            cpuAvgDeltaPct: cpuAvgDeltaPct,
            cpuP95DeltaPct: cpuP95DeltaPct,
            cpuMaxDeltaPct: cpuMaxDeltaPct,
            memoryPeakDeltaBytes: Int64(candidate.metrics.memoryPeakBytes)
                - Int64(baseline.metrics.memoryPeakBytes),
            memoryPeakDeltaPct: memoryPeakDeltaPct,
            thermalPeakDeltaC: thermalDelta,
            netInAvgDeltaBytesPerSec: candidate.metrics.netInAvgBytesPerSec
                - baseline.metrics.netInAvgBytesPerSec,
            netOutAvgDeltaBytesPerSec: candidate.metrics.netOutAvgBytesPerSec
                - baseline.metrics.netOutAvgBytesPerSec,
            verdict: verdict
        )
    }

    // -- Trend ------------------------------------------------------------------

    /// Trend summary plus the OLS slope of CPU over time for a history window.
    /// Returns `nil` for an empty window.
    public static func analyzeTrend(
        windowLabel: String,
        points: [MetricsStore.HistoryPoint]
    ) -> TrendSummary? {
        guard !points.isEmpty else { return nil }
        let ordered = points.sorted { $0.timestampMillis < $1.timestampMillis }

        let cpuAverages = ordered.map(\.cpuAvg)
        let usedBytes = ordered.map(\.memoryUsedAvg)
        let thermalValues = ordered.compactMap(\.thermalAvg)

        // OLS slope of cpuAvg against time (hours). A least-squares fit — not
        // a first/last delta — so outlier buckets don't skew the trend.
        let slope: Double
        if ordered.count >= 2,
           let first = ordered.first,
           let last = ordered.last,
           last.timestampMillis > first.timestampMillis {
            let xs = ordered.map { Double($0.timestampMillis) / 3_600_000.0 }
            let xMean = mean(xs)
            let yMean = mean(cpuAverages)
            var numerator = 0.0
            var denominator = 0.0
            for index in xs.indices {
                numerator += (xs[index] - xMean) * (cpuAverages[index] - yMean)
                denominator += (xs[index] - xMean) * (xs[index] - xMean)
            }
            slope = denominator != 0 ? numerator / denominator : 0.0
        } else {
            slope = 0.0
        }

        return TrendSummary(
            windowLabel: windowLabel,
            bucketCount: ordered.count,
            cpuAvg: mean(cpuAverages),
            cpuMax: ordered.map(\.cpuMax).max() ?? 0,
            cpuSlopePerHour: slope,
            memoryAvgBytes: meanBytes(usedBytes),
            memoryPeakBytes: usedBytes.max() ?? 0,
            thermalPeakC: thermalValues.max(),
            netInAvg: mean(ordered.map(\.netInAvg)),
            netOutAvg: mean(ordered.map(\.netOutAvg))
        )
    }

    // -- Persistence --------------------------------------------------------------

    /// ISO-8601 JSON (sorted keys) for the `app_config` row.
    public static func encodeRuns(_ runs: [BenchmarkRun]) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(runs), as: UTF8.self)
    }

    public static func decodeRuns(_ json: String) throws -> [BenchmarkRun] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([BenchmarkRun].self, from: Data(json.utf8))
    }

    // MARK: - Statistics helpers

    private static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Mean of byte counts, accumulated in Double to avoid UInt64 overflow on
    /// huge sample sets (rounded to the nearest byte).
    private static func meanBytes(_ values: [UInt64]) -> UInt64 {
        guard !values.isEmpty else { return 0 }
        let total = values.reduce(0.0) { $0 + Double($1) }
        return UInt64((total / Double(values.count)).rounded())
    }

    /// Nearest-rank p95: the `ceil(0.95·n)`-th smallest value (index clamped).
    private static func nearestRankP95(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = max(0, min(sorted.count - 1, Int(ceil(0.95 * Double(sorted.count))) - 1))
        return sorted[index]
    }

    /// Relative percentage delta `(candidate - baseline)/baseline·100`;
    /// a zero baseline yields 0 rather than ±infinity.
    private static func relativePct(_ candidate: Double, baseline: Double) -> Double {
        guard baseline != 0 else { return 0 }
        return (candidate - baseline) / baseline * 100
    }
}
