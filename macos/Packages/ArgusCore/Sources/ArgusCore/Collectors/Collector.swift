import ArgusShared
import Foundation

/// A telemetry source polled by the `CollectorBus`.
///
/// A collector reports only the samples it can read; collectors stay independent
/// so one failing sensor never blocks the rest of the cycle.
public protocol Collector: Sendable {
    /// Stable identifier used in logs, config, and failure reports.
    var id: String { get }
    /// Human-readable name for UI and diagnostics.
    var name: String { get }
    /// Produce the current samples. One collector may emit several metrics.
    /// Throw to signal the whole read failed; partial reads return what they got.
    func collect() async throws -> [CollectorSample]
}

/// One metric reading, tagged with the moment it was taken.
public struct CollectorSample: Sendable, Equatable, Codable {
    public let timestamp: Date
    public let payload: CollectorPayload

    public init(timestamp: Date, payload: CollectorPayload) {
        self.timestamp = timestamp
        self.payload = payload
    }
}

/// The union of everything Argus collectors can report.
public enum CollectorPayload: Sendable, Equatable, Codable {
    case cpu(CpuMetrics)
    case memory(MemoryMetrics)
    case gpu(GpuMetrics)
    case npu(NpuMetrics)
    case thermal(ThermalReading)
    case network(NetworkThroughput)
    case brightness(DisplayBrightness)
}

/// A collector that threw during one cycle.
public struct CollectorFailure: Sendable, Equatable {
    public let collectorID: String
    public let message: String

    public init(collectorID: String, message: String) {
        self.collectorID = collectorID
        self.message = message
    }
}

/// One completed collection cycle.
public struct CollectionResult: Sendable {
    public let samples: [CollectorSample]
    public let failures: [CollectorFailure]

    public init(samples: [CollectorSample], failures: [CollectorFailure]) {
        self.samples = samples
        self.failures = failures
    }
}

/// Runs the collectors on a schedule and hands results to the store/UI.
public actor CollectorBus {
    private let collectors: [any Collector]

    public init(collectors: [any Collector]) {
        self.collectors = collectors
    }

    /// Run every collector once. Failures are captured, never thrown: one broken
    /// sensor must not take down the whole cycle.
    public func runOnce() async -> CollectionResult {
        var samples: [CollectorSample] = []
        var failures: [CollectorFailure] = []
        for collector in collectors {
            do {
                samples.append(contentsOf: try await collector.collect())
            } catch {
                failures.append(
                    CollectorFailure(collectorID: collector.id, message: String(describing: error))
                )
            }
        }
        return CollectionResult(samples: samples, failures: failures)
    }

    /// Assemble a `SystemSnapshot` from a collection cycle when both CPU and Memory are present.
    public static func aggregateSnapshot(
        from result: CollectionResult,
        fallbackTimestamp: Date = .now
    ) -> SystemSnapshot? {
        var cpu: CpuMetrics?
        var memory: MemoryMetrics?
        var gpu: GpuMetrics?
        var npu: NpuMetrics?
        var thermal: ThermalReading?
        var network: NetworkThroughput?
        var brightness: DisplayBrightness?
        var latestTimestamp: Date?

        for sample in result.samples {
            if latestTimestamp == nil || sample.timestamp > latestTimestamp! {
                latestTimestamp = sample.timestamp
            }
            switch sample.payload {
            case let .cpu(value): cpu = value
            case let .memory(value): memory = value
            case let .gpu(value): gpu = value
            case let .npu(value): npu = value
            case let .thermal(value): thermal = value
            case let .network(value): network = value
            case let .brightness(value): brightness = value
            }
        }

        guard let cpu, let memory else {
            return nil
        }

        return SystemSnapshot(
            timestamp: latestTimestamp ?? fallbackTimestamp,
            cpu: cpu,
            memory: memory,
            gpu: gpu,
            npu: npu,
            thermal: thermal,
            network: network ?? NetworkThroughput(bytesPerSecondIn: 0, bytesPerSecondOut: 0),
            brightness: brightness
        )
    }

    /// Poll continuously on `interval` and yield aggregated `SystemSnapshot` values.
    public func stream(interval: Duration = .seconds(1)) -> AsyncStream<SystemSnapshot> {
        AsyncStream { continuation in
            let task = Task { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                while !Task.isCancelled {
                    let result = await self.runOnce()
                    if let snapshot = Self.aggregateSnapshot(from: result) {
                        continuation.yield(snapshot)
                    }
                    try? await Task.sleep(for: interval)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
