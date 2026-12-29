import ArgusCore
import Foundation
import Testing

/// `BenchmarkAnalyzer` (summarize/compare/trend/persist) and the cross-platform
/// `export-v1` golden fixtures (shared/specs/export-v1.md §1, enforced byte-for-byte).

// MARK: - File fixtures

private let t0 = Date(timeIntervalSince1970: 1_797_336_000)          // 2026-12-15T12:00:00Z
private let pinnedGeneratedAt = Date(timeIntervalSince1970: 1_797_336_300)  // 2026-12-15T12:05:00Z
private let historyBaseMs: Int64 = 1_700_000_000_000

private func makeSnapshot(
    at date: Date,
    cpu: Double,
    memUsed: UInt64,
    gpu: Double? = nil,
    thermal: Double? = nil,
    netIn: Int = 0,
    netOut: Int = 0
) -> SystemSnapshot {
    SystemSnapshot(
        timestamp: date,
        cpu: CpuMetrics(usagePercent: cpu),
        memory: MemoryMetrics(totalBytes: 16_000_000, usedBytes: memUsed, pressure: .nominal),
        gpu: gpu.map { GpuMetrics(usagePercent: $0) },
        thermal: thermal.map { ThermalReading(sensor: "CPU", celsius: $0) },
        network: NetworkThroughput(bytesPerSecondIn: netIn, bytesPerSecondOut: netOut)
    )
}

private func makePoint(
    atMs: Int64,
    cpuAvg: Double,
    cpuMax: Double,
    memUsed: UInt64,
    gpu: Double? = nil,
    thermal: Double? = nil,
    netIn: Double = 0,
    netOut: Double = 0
) -> MetricsStore.HistoryPoint {
    MetricsStore.HistoryPoint(
        timestampMillis: atMs,
        cpuAvg: cpuAvg,
        cpuMax: cpuMax,
        memoryUsedAvg: memUsed,
        memoryTotalBytes: 16_000_000_000,
        gpuAvg: gpu,
        thermalAvg: thermal,
        netInAvg: netIn,
        netOutAvg: netOut
    )
}

private func makeRun(
    _ name: String = "run",
    cpuAvg: Double,
    cpuP95: Double = 0,
    cpuMax: Double = 0,
    memAvg: UInt64 = 0,
    memPeak: UInt64,
    gpu: Double? = nil,
    thermal: Double? = nil,
    netIn: Double = 0,
    netOut: Double = 0
) -> BenchmarkRun {
    BenchmarkRun(
        name: name,
        startedAt: t0,
        endedAt: t0.addingTimeInterval(60),
        sampleCount: 1,
        metrics: BenchmarkMetrics(
            cpuAvg: cpuAvg,
            cpuP95: cpuP95,
            cpuMax: cpuMax,
            memoryAvgBytes: memAvg,
            memoryPeakBytes: memPeak,
            gpuAvg: gpu,
            thermalPeakC: thermal,
            netInAvgBytesPerSec: netIn,
            netOutAvgBytesPerSec: netOut,
            durationSeconds: 60
        )
    )
}

/// The two canonical golden rows (shared/specs/fixtures/export-v1-raw.*).
private let goldenFullRow = SystemSnapshot(
    timestamp: t0,
    cpu: CpuMetrics(usagePercent: 42.5),
    memory: MemoryMetrics(totalBytes: 17_179_869_184, usedBytes: 8_589_934_592, pressure: .nominal),
    gpu: GpuMetrics(usagePercent: 18.25),
    npu: NpuMetrics(usagePercent: 5.5),
    thermal: ThermalReading(sensor: "CPU", celsius: 51.25),
    network: NetworkThroughput(bytesPerSecondIn: 102_400, bytesPerSecondOut: 20_480),
    brightness: DisplayBrightness(level: 0.75)
)

private let goldenMinimalRow = SystemSnapshot(
    timestamp: t0.addingTimeInterval(1),
    cpu: CpuMetrics(usagePercent: 12.5),
    memory: MemoryMetrics(totalBytes: 17_179_869_184, usedBytes: 8_589_934_592, pressure: .nominal),
    network: NetworkThroughput(bytesPerSecondIn: 0, bytesPerSecondOut: 0)
)

@Suite
struct BenchmarkAndExportGoldenTests {

    // MARK: - BenchmarkAnalyzer

    @Suite
    struct BenchmarkAnalyzerTests {

        @Test func summarizeSnapshotsComputesEveryField() throws {
            var snapshots: [SystemSnapshot] = []
            for index in 0..<20 {
                snapshots.append(
                    makeSnapshot(
                        at: t0.addingTimeInterval(Double(index)),
                        cpu: Double(index + 1),                       // 1...20
                        memUsed: 1_000_000 + UInt64(index) * 1_000,   // 1_000_000...1_019_000
                        gpu: index < 5 ? Double((index + 1) * 10) : nil,     // 10...50
                        thermal: index < 3 ? 60 + Double(index * 10) : nil,  // 60,70,80
                        netIn: index * 100,
                        netOut: index * 10
                    )
                )
            }
            let id = UUID()
            let run = try #require(
                BenchmarkAnalyzer.summarize(name: "build", snapshots: snapshots, id: id)
            )

            let expected = BenchmarkRun(
                id: id,
                name: "build",
                startedAt: t0,
                endedAt: t0.addingTimeInterval(19),
                sampleCount: 20,
                metrics: BenchmarkMetrics(
                    cpuAvg: 10.5,
                    cpuP95: 19.0,        // nearest-rank: ceil(0.95·20)=19 → 19th smallest
                    cpuMax: 20.0,
                    memoryAvgBytes: 1_009_500,
                    memoryPeakBytes: 1_019_000,
                    gpuAvg: 30.0,        // mean over the 5 GPU-reporting samples only
                    thermalPeakC: 80.0,
                    netInAvgBytesPerSec: 950.0,
                    netOutAvgBytesPerSec: 95.0,
                    durationSeconds: 19.0
                )
            )
            #expect(run == expected)
        }

        @Test func summarizeSortsUnorderedInput() throws {
            let snapshots = [
                makeSnapshot(at: t0.addingTimeInterval(10), cpu: 30, memUsed: 3_000),
                makeSnapshot(at: t0, cpu: 10, memUsed: 1_000),
                makeSnapshot(at: t0.addingTimeInterval(5), cpu: 20, memUsed: 2_000),
            ]
            let run = try #require(BenchmarkAnalyzer.summarize(name: "s", snapshots: snapshots))
            #expect(run.startedAt == t0)
            #expect(run.endedAt == t0.addingTimeInterval(10))
            #expect(run.metrics.durationSeconds == 10)
            #expect(run.metrics.cpuAvg == 20)
            #expect(run.metrics.cpuP95 == 30)  // n=3 → ceil(2.85)=3 → max
        }

        @Test func p95NearestRankAcrossSampleCounts() throws {
            // n=1 → index 0; n=3 → ceil(2.85)=3 → max; n=20 → 19th smallest.
            let twentyValues: [Double] = [5, 95, 50, 75, 20, 60, 10, 80, 30, 40,
                                          90, 70, 15, 65, 35, 85, 25, 55, 45, 99]
            let cases: [(values: [Double], expected: Double)] = [
                ([37], 37),
                ([10, 30, 20], 30),
                (twentyValues, 95),   // sorted 19th value of 20
                ((1...100).map(Double.init), 95),
            ]
            for testCase in cases {
                let snapshots = testCase.values.map { makeSnapshot(at: t0, cpu: $0, memUsed: 1_000) }
                let run = try #require(BenchmarkAnalyzer.summarize(name: "p95", snapshots: snapshots))
                #expect(run.metrics.cpuP95 == testCase.expected, "\(testCase.values.count) samples")
            }
        }

        @Test func nilOptionalsStayNilWhenSensorNeverReported() throws {
            let snapshots = [
                makeSnapshot(at: t0, cpu: 10, memUsed: 1_000),
                makeSnapshot(at: t0.addingTimeInterval(1), cpu: 20, memUsed: 2_000),
            ]
            let run = try #require(BenchmarkAnalyzer.summarize(name: "s", snapshots: snapshots))
            #expect(run.metrics.gpuAvg == nil)
            #expect(run.metrics.thermalPeakC == nil)
            #expect(run.metrics.cpuAvg == 15)
        }

        @Test func emptyInputsReturnNil() {
            #expect(BenchmarkAnalyzer.summarize(name: "s", snapshots: []) == nil)
            #expect(BenchmarkAnalyzer.summarize(name: "s", historyPoints: []) == nil)
            #expect(BenchmarkAnalyzer.analyzeTrend(windowLabel: "7d", points: []) == nil)
        }

        @Test func summarizeHistoryPointsComputesEveryField() throws {
            var points: [MetricsStore.HistoryPoint] = []
            for index in 0..<5 {
                let cpuValue = Double((index + 1) * 10)                       // 10...50
                let gpuValue: Double? = index < 3 ? 50 + Double(index * 10) : nil     // 50,60,70
                let thermalValue: Double? = index < 2 ? 40 + Double(index * 10) : nil // 40,50
                points.append(
                    makePoint(
                        atMs: historyBaseMs + Int64(index) * 60_000,
                        cpuAvg: cpuValue,
                        cpuMax: cpuValue + 5,                                  // 15...55
                        memUsed: UInt64((index + 1) * 1_000),                  // 1_000...5_000
                        gpu: gpuValue,
                        thermal: thermalValue,
                        netIn: Double((index + 1) * 100),
                        netOut: Double((index + 1) * 10)
                    )
                )
            }
            let historyID = UUID()
            let summarized = BenchmarkAnalyzer.summarize(
                name: "7d window",
                historyPoints: points,
                id: historyID
            )
            let run = try #require(summarized)

            let expected = BenchmarkRun(
                id: historyID,
                name: "7d window",
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                endedAt: Date(timeIntervalSince1970: 1_700_000_240),
                sampleCount: 5,
                metrics: BenchmarkMetrics(
                    cpuAvg: 30,
                    cpuP95: 50,     // n=5 → ceil(4.75)=5 → max cpuAvg
                    cpuMax: 55,
                    memoryAvgBytes: 3_000,
                    memoryPeakBytes: 5_000,
                    gpuAvg: 60,
                    thermalPeakC: 50,
                    netInAvgBytesPerSec: 300,
                    netOutAvgBytesPerSec: 30,
                    durationSeconds: 240
                )
            )
            #expect(run == expected)
        }

        @Test func compareDeltasAndVerdicts() {
            let baseline = makeRun(
                "baseline",
                cpuAvg: 50, cpuP95: 80, cpuMax: 100,
                memPeak: 1_000_000, thermal: 75, netIn: 1_000, netOut: 500
            )

            // CPU regression: +20% average CPU.
            let cpuRegressed = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 60, cpuP95: 80, cpuMax: 100, memPeak: 1_000_000,
                                   thermal: 75, netIn: 1_000, netOut: 500)
            )
            #expect(cpuRegressed.verdict == .regressed)
            #expect(cpuRegressed.cpuAvgDeltaPct == 20)
            #expect(cpuRegressed.cpuP95DeltaPct == 0)
            #expect(cpuRegressed.memoryPeakDeltaBytes == 0)
            #expect(cpuRegressed.thermalPeakDeltaC == 0)
            #expect(cpuRegressed.netInAvgDeltaBytesPerSec == 0)

            // CPU improvement: −20%.
            let improved = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 40, memPeak: 1_000_000)
            )
            #expect(improved.verdict == .improved)
            #expect(improved.cpuAvgDeltaPct == -20)

            // Memory regression/improvement drive the verdict independently.
            let memRegressed = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 50, memPeak: 1_040_000)
            )
            #expect(memRegressed.verdict == .regressed)
            #expect(memRegressed.memoryPeakDeltaBytes == 40_000)
            #expect(abs(memRegressed.memoryPeakDeltaPct - 4) < 1e-9)

            let memImproved = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 50, memPeak: 960_000)
            )
            #expect(memImproved.verdict == .improved)

            // Neutral inside tolerances (+1% CPU, +2% memory)…
            let neutral = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 50.5, memPeak: 1_020_000)
            )
            #expect(neutral.verdict == .neutral)

            // …and exactly at the tolerance boundary (strict >, so still neutral).
            let boundary = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 51, memPeak: 1_030_000)
            )
            #expect(boundary.verdict == .neutral)

            // A zero baseline never fabricates ±infinity deltas.
            let fromZero = BenchmarkAnalyzer.compare(
                baseline: makeRun(cpuAvg: 0, memPeak: 0),
                candidate: makeRun(cpuAvg: 10, memPeak: 5_000)
            )
            #expect(fromZero.cpuAvgDeltaPct == 0)
            #expect(fromZero.memoryPeakDeltaPct == 0)
            #expect(fromZero.verdict == .neutral)

            // Thermal delta is nil when either run lacks the sensor.
            let noThermal = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 50, memPeak: 1_000_000, thermal: nil)
            )
            #expect(noThermal.thermalPeakDeltaC == nil)

            // Absolute (not relative) network deltas.
            let hotter = BenchmarkAnalyzer.compare(
                baseline: baseline,
                candidate: makeRun(cpuAvg: 50, memPeak: 1_000_000, thermal: 85,
                                   netIn: 1_200, netOut: 600)
            )
            #expect(hotter.thermalPeakDeltaC == 10)
            #expect(hotter.netInAvgDeltaBytesPerSec == 200)
            #expect(hotter.netOutAvgDeltaBytesPerSec == 100)
            #expect(hotter.verdict == .neutral)
        }

        @Test func customTolerancesShiftTheVerdict() {
            let baseline = makeRun(cpuAvg: 50, memPeak: 1_000_000)
            let slightlyWorse = makeRun(cpuAvg: 55, memPeak: 1_000_000)  // +10%

            #expect(
                BenchmarkAnalyzer.compare(baseline: baseline, candidate: slightlyWorse).verdict
                    == .regressed
            )
            #expect(
                BenchmarkAnalyzer
                    .compare(baseline: baseline, candidate: slightlyWorse, cpuTolerancePct: 15)
                    .verdict == .neutral
            )
        }

        @Test func trendSlopesPositiveNegativeAndFlat() throws {
            func points(_ cpuAverages: [Double]) -> [MetricsStore.HistoryPoint] {
                var result: [MetricsStore.HistoryPoint] = []
                for (index, value) in cpuAverages.enumerated() {
                    let timestamp = historyBaseMs + Int64(index) * 3_600_000
                    result.append(
                        makePoint(
                            atMs: timestamp,
                            cpuAvg: value,
                            cpuMax: value + 2,
                            memUsed: 1_000,
                            netIn: 10,
                            netOut: 5
                        )
                    )
                }
                return result
            }

            let rising = try #require(
                BenchmarkAnalyzer.analyzeTrend(windowLabel: "24h", points: points([10, 20, 30]))
            )
            #expect(rising.cpuSlopePerHour == 10)
            #expect(rising.cpuAvg == 20)
            #expect(rising.cpuMax == 32)
            #expect(rising.bucketCount == 3)
            #expect(rising.windowLabel == "24h")
            #expect(rising.memoryAvgBytes == 1_000)
            #expect(rising.memoryPeakBytes == 1_000)
            #expect(rising.thermalPeakC == nil)
            #expect(rising.netInAvg == 10)
            #expect(rising.netOutAvg == 5)

            let falling = try #require(
                BenchmarkAnalyzer.analyzeTrend(windowLabel: "7d", points: points([30, 20, 10]))
            )
            #expect(falling.cpuSlopePerHour == -10)

            let flat = try #require(
                BenchmarkAnalyzer.analyzeTrend(windowLabel: "30d", points: points([15, 15, 15]))
            )
            #expect(flat.cpuSlopePerHour == 0)
        }

        @Test func trendSinglePointAndZeroSpanStayAtZeroSlope() throws {
            let single = try #require(
                BenchmarkAnalyzer.analyzeTrend(
                    windowLabel: "1h",
                    points: [makePoint(atMs: historyBaseMs, cpuAvg: 42, cpuMax: 44, memUsed: 2_000)]
                )
            )
            #expect(single.bucketCount == 1)
            #expect(single.cpuSlopePerHour == 0)
            #expect(single.cpuAvg == 42)
            #expect(single.cpuMax == 44)

            let zeroSpan = try #require(
                BenchmarkAnalyzer.analyzeTrend(
                    windowLabel: "1h",
                    points: [
                        makePoint(atMs: historyBaseMs, cpuAvg: 10, cpuMax: 12, memUsed: 1),
                        makePoint(atMs: historyBaseMs, cpuAvg: 20, cpuMax: 22, memUsed: 2),
                    ]
                )
            )
            #expect(zeroSpan.cpuSlopePerHour == 0)
            #expect(zeroSpan.cpuAvg == 15)
        }

        @Test func trendUsesLeastSquaresNotFirstLastDelta() throws {
            // xs = 0h, 1h, 3h; ys = 0, 10, 20 → OLS slope = 45/7 ≈ 6.43
            // (a naive first/last delta would report 20/3 ≈ 6.67).
            let points = [
                makePoint(atMs: historyBaseMs, cpuAvg: 0, cpuMax: 0, memUsed: 1),
                makePoint(atMs: historyBaseMs + 3_600_000, cpuAvg: 10, cpuMax: 10, memUsed: 1),
                makePoint(atMs: historyBaseMs + 3 * 3_600_000, cpuAvg: 20, cpuMax: 20, memUsed: 1),
            ]
            let trend = try #require(BenchmarkAnalyzer.analyzeTrend(windowLabel: "7d", points: points))
            #expect(abs(trend.cpuSlopePerHour - 45.0 / 7.0) < 1e-9)
        }

        @Test func runsRoundTripThroughJSON() throws {
            let runs = [
                makeRun(
                    "baseline",
                    cpuAvg: 50, cpuP95: 80, cpuMax: 100,
                    memAvg: 900_000, memPeak: 1_000_000,
                    gpu: 25, thermal: 75, netIn: 1_000, netOut: 500
                ),
                BenchmarkRun(
                    name: "candidate",
                    startedAt: t0.addingTimeInterval(60),
                    endedAt: t0.addingTimeInterval(120),
                    sampleCount: 60,
                    metrics: BenchmarkMetrics(
                        cpuAvg: 45, cpuP95: 70, cpuMax: 90,
                        memoryAvgBytes: 800_000, memoryPeakBytes: 950_000,
                        gpuAvg: nil, thermalPeakC: nil,
                        netInAvgBytesPerSec: 900, netOutAvgBytesPerSec: 450,
                        durationSeconds: 60
                    )
                ),
            ]
            let json = try BenchmarkAnalyzer.encodeRuns(runs)
            #expect(try BenchmarkAnalyzer.decodeRuns(json) == runs)
            #expect(BenchmarkAnalyzer.configStorageKey == "saved_benchmarks_v1")
            #expect(throws: DecodingError.self) {
                try BenchmarkAnalyzer.decodeRuns("definitely not json")
            }
        }
    }

    // MARK: - Golden fixtures (export-v1 §1)

    @Suite
    struct GoldenFixtureTests {
        /// …/Tests/ArgusCoreTests → Tests → ArgusCore → Packages → macos → repo root.
        private static let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        private static func fixtureURL(_ name: String) -> URL {
            repoRoot.appendingPathComponent("shared/specs/fixtures/\(name)")
        }

        @Test func csvMatchesGoldenFixtureByteForByte() throws {
            let fixture = try String(contentsOf: Self.fixtureURL("export-v1-raw.csv"), encoding: .utf8)
            let produced = MetricsExporter.csv(from: [goldenFullRow, goldenMinimalRow])
            #expect(produced == fixture)
            #expect(MetricsExporter.csvColumns.count == 11)
            // Header + 2 rows, with the trailing newline preserved.
            #expect(fixture.hasSuffix("\n"))
            #expect(fixture.split(separator: "\n").count == 3)
        }

        @Test func envelopeJSONMatchesGoldenFixtureByteForByte() throws {
            let fixture = try Data(contentsOf: Self.fixtureURL("export-v1-raw.json"))
            let produced = try MetricsExporter.exportEnvelopeJSON(
                snapshots: [goldenFullRow, goldenMinimalRow],
                tier: .raw,
                windowStart: t0,
                windowEnd: t0.addingTimeInterval(1),
                platform: "macos",
                argusVersion: "0.1.0",
                generatedAt: pinnedGeneratedAt
            )
            #expect(produced == fixture)
        }

        @Test func envelopeGeneratedAtDefaultsToNowWhenOmitted() throws {
            // Backward compatibility: pre-`generatedAt` call sites keep working.
            let data = try MetricsExporter.exportEnvelopeJSON(
                snapshots: [],
                tier: .fifteenMinutes,
                windowStart: t0,
                windowEnd: t0.addingTimeInterval(60)
            )
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((object["generated_at"] as? String)?.hasSuffix("Z") == true)
            #expect(object["samples"] is [Any])
        }
    }
}
