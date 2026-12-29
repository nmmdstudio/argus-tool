import Foundation

/// One point-in-time reading of every metric Argus tracks on a host.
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

/// GPU utilization.
public struct GpuMetrics: Sendable, Equatable, Codable {
    /// 0...100
    public var usagePercent: Double

    public init(usagePercent: Double) {
        self.usagePercent = usagePercent
    }
}

/// NPU (Apple Neural Engine) utilization.
public struct NpuMetrics: Sendable, Equatable, Codable {
    /// 0...100
    public var usagePercent: Double

    public init(usagePercent: Double) {
        self.usagePercent = usagePercent
    }
}

/// One temperature sensor reading.
public struct ThermalReading: Sendable, Equatable, Codable {
    public var sensor: String
    public var celsius: Double

    public init(sensor: String, celsius: Double) {
        self.sensor = sensor
        self.celsius = celsius
    }
}

/// Interface throughput computed from per-interface byte counters between polls.
public struct NetworkThroughput: Sendable, Equatable, Codable {
    public var bytesPerSecondIn: Int
    public var bytesPerSecondOut: Int

    public init(bytesPerSecondIn: Int, bytesPerSecondOut: Int) {
        self.bytesPerSecondIn = bytesPerSecondIn
        self.bytesPerSecondOut = bytesPerSecondOut
    }
}

/// Screen brightness of the primary display.
public struct DisplayBrightness: Sendable, Equatable, Codable {
    /// 0...1
    public var level: Double

    public init(level: Double) {
        self.level = level
    }
}

/// One listening TCP/UDP socket mapped to its owning process and project.
public struct PortEntry: Identifiable, Sendable, Equatable, Codable {
    public enum Transport: String, Sendable, Codable {
        case tcp, udp
    }

    public var port: UInt16
    public var transport: Transport
    public var pid: Int32
    public var processName: String
    /// Project label resolved from the process working directory (ADR-004),
    /// e.g. "argus-tool" from the nearest `.git`.
    public var project: String?
    /// Active git branch resolved from `.git/HEAD` without spawning a subprocess.
    public var gitBranch: String?

    public var id: String {
        "\(transport.rawValue):\(port):\(pid)"
    }

    public init(
        port: UInt16,
        transport: Transport,
        pid: Int32,
        processName: String,
        project: String? = nil,
        gitBranch: String? = nil
    ) {
        self.port = port
        self.transport = transport
        self.pid = pid
        self.processName = processName
        self.project = project
        self.gitBranch = gitBranch
    }
}
