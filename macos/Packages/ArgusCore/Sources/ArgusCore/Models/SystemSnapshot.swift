import Foundation

/// One point-in-time reading of every metric Argus tracks on a host.
///
/// TODO(M1): Build snapshots by aggregating the `[CollectorSample]`s produced each
/// collection cycle (CollectorBus) so the UI and exporters consume a single value type.
/// TODO(M0): Keep field names in lockstep with `shared/schema/v1.sql` and
/// `shared/specs/export-v1.md` once those specs land.
public struct SystemSnapshot: Sendable, Equatable, Codable {
    public var timestamp: Date
    public var cpu: CpuMetrics
    public var memory: MemoryMetrics
    public var gpu: GpuMetrics?
    public var npu: NpuMetrics?
    public var thermal: ThermalReading?
    public var network: NetworkThroughput
    public var brightness: DisplayBrightness?

    public init(
        timestamp: Date,
        cpu: CpuMetrics,
        memory: MemoryMetrics,
        gpu: GpuMetrics? = nil,
        npu: NpuMetrics? = nil,
        thermal: ThermalReading? = nil,
        network: NetworkThroughput,
        brightness: DisplayBrightness? = nil
    ) {
        self.timestamp = timestamp
        self.cpu = cpu
        self.memory = memory
        self.gpu = gpu
        self.npu = npu
        self.thermal = thermal
        self.network = network
        self.brightness = brightness
    }
}

/// Total system-wide CPU utilization.
/// TODO(M1): add per-core / load-average detail if the dashboard needs it.
public struct CpuMetrics: Sendable, Equatable, Codable {
    /// 0...100
    public var usagePercent: Double

    public init(usagePercent: Double) {
        self.usagePercent = usagePercent
    }
}

/// RAM utilization and memory pressure.
public struct MemoryMetrics: Sendable, Equatable, Codable {
    public enum Pressure: String, Sendable, Codable {
        case nominal, warning, critical
    }

    public var totalBytes: UInt64
    public var usedBytes: UInt64
    public var pressure: Pressure

    public init(totalBytes: UInt64, usedBytes: UInt64, pressure: Pressure) {
        self.totalBytes = totalBytes
        self.usedBytes = usedBytes
        self.pressure = pressure
    }
}

/// GPU utilization. TODO(M1): IOReport on Apple Silicon (ADR-002).
public struct GpuMetrics: Sendable, Equatable, Codable {
    /// 0...100
    public var usagePercent: Double

    public init(usagePercent: Double) {
        self.usagePercent = usagePercent
    }
}

/// NPU (Apple Neural Engine) utilization. TODO(M1): IOReport ANE channels (ADR-002).
public struct NpuMetrics: Sendable, Equatable, Codable {
    /// 0...100
    public var usagePercent: Double

    public init(usagePercent: Double) {
        self.usagePercent = usagePercent
    }
}

/// One temperature sensor reading.
/// TODO(M1): IOHIDEventSystem / SMC on Apple Silicon; decide privileged vs
/// user-space per the ADR-002 sensor spike.
public struct ThermalReading: Sendable, Equatable, Codable {
    public var sensor: String
    public var celsius: Double

    public init(sensor: String, celsius: Double) {
        self.sensor = sensor
        self.celsius = celsius
    }
}

/// Interface throughput computed from per-interface byte counters between polls.
/// TODO(M1): getifaddrs deltas → bytes/sec, skip loopback.
public struct NetworkThroughput: Sendable, Equatable, Codable {
    public var bytesPerSecondIn: Int
    public var bytesPerSecondOut: Int

    public init(bytesPerSecondIn: Int, bytesPerSecondOut: Int) {
        self.bytesPerSecondIn = bytesPerSecondIn
        self.bytesPerSecondOut = bytesPerSecondOut
    }
}

/// Screen brightness of the primary display.
/// TODO(M1): CoreDisplay with an IOKit fallback for external displays.
public struct DisplayBrightness: Sendable, Equatable, Codable {
    /// 0...1
    public var level: Double

    public init(level: Double) {
        self.level = level
    }
}
