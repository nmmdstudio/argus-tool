import Foundation

/// GPU, NPU (Apple Neural Engine), and thermal sensors.
///
/// Per ADR-002, run the Apple Silicon spike first: `IOReport` (GPU/ANE/power) and
/// `IOHIDEventSystem` (temperatures) often work in user space on Apple Silicon,
/// while Intel SMC or restricted counters may need root. Only readings that
/// genuinely require elevation go through the ArgusHelper XPC daemon — keep the
/// user-space path first, helper as fallback.
///
/// TODO(M1): Implement `collect()` after the sensor spike, behind small
/// `SensorProvider` seams so each source can be swapped out:
///  - GPU: IOReport GPU utilization channels.
///  - NPU: IOReport ANE power/utilization channels.
///  - Thermal: IOHIDEventSystem temperatures; SMC fallback for Intel Macs.
///  - Privileged reads: `HelperProtocol.readHardwareSensors(reply:)` over XPC,
///    with a graceful no-helper fallback (ARCHITECTURE.md §3).
public struct GpuNpuThermalCollector: Collector {
    public let id = "gpu-npu-thermal"
    public let name = "GPU / NPU / Thermal"

    public init() {}

    public func collect() async throws -> [CollectorSample] {
        // Stub: no samples until the M1 sensor spike (ADR-002) lands.
        return []
    }
}
