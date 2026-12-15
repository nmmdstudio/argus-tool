import Foundation

/// CPU and RAM utilization from Mach host APIs — fully user-space, no helper needed.
///
/// TODO(M1): Implement `collect()`:
///  - CPU: `host_statistics64(HOST_CPU_LOAD_INFO)` tick deltas between reads →
///    `usagePercent`. Delta math needs the previous sample's state: hold it in a
///    `final class` with a lock or make this an actor — the protocol's `collect()`
///    is nonmutating, so a plain struct cannot store deltas.
///  - Memory: `host_statistics64(HOST_VM_INFO64)` → used/wired bytes and pressure
///    flags; `sysctl("hw.memsize")` → `totalBytes`.
///  - Pressure: map the VM pressure level → `MemoryMetrics.Pressure`.
public struct CpuMemoryCollector: Collector {
    public let id = "cpu-memory"
    public let name = "CPU & Memory"

    public init() {}

    public func collect() async throws -> [CollectorSample] {
        // Stub: deliberately returns no samples until the Mach implementation lands,
        // so no fake data ever reaches the store or the exporters.
        return []
    }
}
