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
///
/// TODO(M1): Add the polling loop (1s cadence, AsyncStream of results) with
/// pause/resume for App Nap and low-power mode. Per ADR-003, batch writes into
/// the MetricsStore ring buffer from here, never per-sample disk writes.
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
                // TODO(M1): route through os.Logger with the collector id + correlation id.
                failures.append(
                    CollectorFailure(collectorID: collector.id, message: String(describing: error))
                )
            }
        }
        return CollectionResult(samples: samples, failures: failures)
    }
}
