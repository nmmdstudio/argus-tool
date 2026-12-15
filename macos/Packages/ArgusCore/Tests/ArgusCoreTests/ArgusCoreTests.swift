import ArgusCore
import Foundation
import Testing

// Coverage for the scaffold's real behavior: exports, ping throttle, bus
// aggregation, store buffering. The collectors themselves are stubs until M1;
// their implementations get their own focused tests as they land.

@Suite
struct MetricsExporterTests {
    private static let header = MetricsExporter.csvColumns.joined(separator: ",")

    private static func fullSnapshot() -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 0),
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
    }

    private static func minimalSnapshot() -> SystemSnapshot {
        SystemSnapshot(
            timestamp: Date(timeIntervalSince1970: 0),
            cpu: CpuMetrics(usagePercent: 42.5),
            memory: MemoryMetrics(
                totalBytes: 34_359_738_368,
                usedBytes: 17_179_869_184,
                pressure: .warning
            ),
            network: NetworkThroughput(bytesPerSecondIn: 1_048_576, bytesPerSecondOut: 131_072)
        )
    }

    private static func rows(in csv: String) -> [[String]] {
        csv.split(separator: "\n")
            .map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
    }

    @Test func csvWithNoSnapshotsIsJustTheHeader() {
        #expect(MetricsExporter.csv(from: []) == Self.header + "\n")
    }

    @Test func csvRendersEveryColumn() {
        let csv = MetricsExporter.csv(from: [Self.fullSnapshot()])
        let rows = Self.rows(in: csv)
        #expect(rows.count == 2)
        #expect(rows[0] == MetricsExporter.csvColumns)
        let row = rows[1]
        #expect(row.count == MetricsExporter.csvColumns.count)
        #expect(row[0] == "1970-01-01T00:00:00Z")
        #expect(row[1] == "42.5")
        #expect(row[2] == "17179869184")
        #expect(row[3] == "34359738368")
        #expect(row[4] == "warning")
        #expect(row[5] == "88.8")
        #expect(row[6] == "12.3")
        #expect(row[7] == "65.5")
        #expect(row[8] == "1048576")
        #expect(row[9] == "131072")
        #expect(row[10] == "0.75")
    }

    @Test func csvLeavesMissingOptionalsEmpty() {
        let csv = MetricsExporter.csv(from: [Self.minimalSnapshot()])
        let row = Self.rows(in: csv)[1]
        #expect(row[2] == "17179869184")
        #expect(row[5].isEmpty)
        #expect(row[6].isEmpty)
        #expect(row[7].isEmpty)
        #expect(row[10].isEmpty)
    }

    @Test func jsonRoundTripsSnapshots() throws {
        let snapshots = [Self.fullSnapshot(), Self.minimalSnapshot()]
        let data = try MetricsExporter.json(from: snapshots)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([SystemSnapshot].self, from: data)

        #expect(decoded == snapshots)
    }
}

@Suite
struct ActiveDevicePingTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func dueWhenNeverSent() {
        #expect(ActiveDevicePing.isDue(lastPingAt: nil, now: now))
    }

    @Test func notDueBefore24Hours() {
        #expect(!ActiveDevicePing.isDue(lastPingAt: now - 23 * 60 * 60, now: now))
    }

    @Test func dueAtExactly24Hours() {
        #expect(ActiveDevicePing.isDue(lastPingAt: now - 24 * 60 * 60, now: now))
    }

    @Test func payloadEncodesSpecFieldNames() throws {
        let id = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let data = try JSONEncoder().encode(
            ActiveDevicePing.Payload(installID: id, platform: .macOS)
        )
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains(#""install_id":"00000000-0000-0000-0000-000000000001""#))
        #expect(json.contains(#""platform":"macos""#))
    }
}

@Suite
struct CollectorBusTests {
    private struct StubCollector: Collector {
        let id = "stub"
        let name = "Stub Collector"

        func collect() async throws -> [CollectorSample] {
            [
                CollectorSample(
                    timestamp: Date(timeIntervalSince1970: 0),
                    payload: .cpu(CpuMetrics(usagePercent: 10))
                )
            ]
        }
    }

    private struct ThrowingCollector: Collector {
        struct SensorUnavailable: Error, Sendable {}

        let id = "throws"
        let name = "Always Fails"

        func collect() async throws -> [CollectorSample] {
            throw SensorUnavailable()
        }
    }

    @Test func aggregatesSamplesAcrossCollectors() async {
        let bus = CollectorBus(collectors: [StubCollector(), StubCollector()])
        let result = await bus.runOnce()
        #expect(result.samples.count == 2)
        #expect(result.failures.isEmpty)
    }

    @Test func capturesFailuresWithoutStoppingTheCycle() async throws {
        let bus = CollectorBus(collectors: [ThrowingCollector(), StubCollector()])
        let result = await bus.runOnce()

        #expect(result.samples.count == 1)
        #expect(result.failures.count == 1)

        let failure = try #require(result.failures.first)
        #expect(failure.collectorID == "throws")
        #expect(!failure.message.isEmpty)
    }
}

@Suite
struct MetricsStoreTests {
    @Test func buffersUntilFlushed() async {
        let store = MetricsStore()
        let sample = CollectorSample(
            timestamp: Date(timeIntervalSince1970: 0),
            payload: .memory(MemoryMetrics(totalBytes: 1, usedBytes: 1, pressure: .nominal))
        )

        await store.append(sample)
        await store.append(sample)
        let buffered = await store.bufferedCount
        #expect(buffered == 2)

        let flushed = await store.flush()
        #expect(flushed == [sample, sample])

        let afterFlush = await store.bufferedCount
        #expect(afterFlush == 0)
    }
}
