import Foundation

/// Network throughput and display brightness — both readable in user space.
///
/// TODO(M1): Implement `collect()`:
///  - Network: `getifaddrs()` byte counters per interface; keep previous totals
///    (same delta-state caveat as CpuMemoryCollector — class/actor or a lock,
///    since `collect()` is nonmutating), divide by elapsed seconds, skip `lo0`.
///  - Brightness: CoreDisplay display services for built-in panels, with an
///    IOKit `IODisplayGetFloatParameter` fallback for external displays (DDC/CI
///    is slow — poll it lazily, never on the 1s cadence).
public struct NetworkBrightnessCollector: Collector {
    public let id = "network-brightness"
    public let name = "Network & Brightness"

    public init() {}

    public func collect() async throws -> [CollectorSample] {
        // Stub: no samples until the getifaddrs/CoreDisplay implementation lands.
        return []
    }
}
