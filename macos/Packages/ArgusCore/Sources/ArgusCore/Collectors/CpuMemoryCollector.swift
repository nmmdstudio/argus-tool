#if os(macOS)
import ArgusShared
import Darwin
import Foundation

/// CPU and RAM utilization from Mach host APIs — fully user-space, no helper needed.
public actor CpuMemoryCollector: Collector {
    public let id = "cpu-memory"
    public let name = "CPU & Memory"

    private struct CpuTicks: Sendable {
        let user: UInt64
        let system: UInt64
        let idle: UInt64
        let nice: UInt64
    }

    private var previousTicks: CpuTicks?

    public init() {}

    public func collect() async throws -> [CollectorSample] {
        let now = Date()
        var samples: [CollectorSample] = []

        if let cpuPercent = try await readCpuUsagePercent() {
            samples.append(CollectorSample(timestamp: now, payload: .cpu(CpuMetrics(usagePercent: cpuPercent))))
        }

        if let memory = readMemoryMetrics() {
            samples.append(CollectorSample(timestamp: now, payload: .memory(memory)))
        }

        return samples
    }

    private func readCpuUsagePercent() async throws -> Double? {
        guard var ticks = Self.readCpuTicks() else {
            return nil
        }

        if previousTicks == nil {
            previousTicks = ticks
            try await Task.sleep(for: .milliseconds(150))
            guard let secondTicks = Self.readCpuTicks() else {
                return nil
            }
            ticks = secondTicks
        }

        guard let prev = previousTicks else {
            previousTicks = ticks
            return nil
        }
        previousTicks = ticks

        let userDiff = ticks.user &- prev.user
        let systemDiff = ticks.system &- prev.system
        let idleDiff = ticks.idle &- prev.idle
        let niceDiff = ticks.nice &- prev.nice
        let total = userDiff &+ systemDiff &+ idleDiff &+ niceDiff
        guard total > 0 else { return 0 }

        let active = userDiff &+ systemDiff &+ niceDiff
        let percent = (Double(active) / Double(total)) * 100.0
        return min(max((percent * 10).rounded() / 10, 0), 100)
    }

    private static func readCpuTicks() -> CpuTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return nil
        }
        return CpuTicks(
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3)
        )
    }

    private func readMemoryMetrics() -> MemoryMetrics? {
        var totalBytes: UInt64 = 0
        var totalSize = MemoryLayout<UInt64>.stride
        guard sysctlbyname("hw.memsize", &totalBytes, &totalSize, nil, 0) == 0, totalBytes > 0 else {
            return nil
        }

        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)

        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &vmStats) { statsPtr in
            statsPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            return nil
        }

        let usedPages = UInt64(vmStats.active_count)
            &+ UInt64(vmStats.wire_count)
            &+ UInt64(vmStats.compressor_page_count)
        let usedBytes = min(usedPages &* UInt64(pageSize), totalBytes)

        var pressureLevel: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.stride
        _ = sysctlbyname("kern.memorystatus_vm_pressure_level", &pressureLevel, &pressureSize, nil, 0)

        let pressure: MemoryMetrics.Pressure = switch pressureLevel {
        case 4: .critical
        case 2: .warning
        default: .nominal
        }

        return MemoryMetrics(totalBytes: totalBytes, usedBytes: usedBytes, pressure: pressure)
    }
}
#endif
