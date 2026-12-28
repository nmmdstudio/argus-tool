import ArgusCore
import Foundation

// argus-probe — CLI harness verifying real macOS collectors, network address detection,
// and libproc port monitoring without booting Argus.app.

let collectors: [any Collector] = [
    CpuMemoryCollector(),
    GpuNpuThermalCollector(),
    NetworkBrightnessCollector(),
]
let bus = CollectorBus(collectors: collectors)
let result = await bus.runOnce()

print("argus-probe: \(result.samples.count) sample(s), \(result.failures.count) failure(s)")
if let snapshot = CollectorBus.aggregateSnapshot(from: result) {
    let usedGB = Double(snapshot.memory.usedBytes) / 1_073_741_824
    let totalGB = Double(snapshot.memory.totalBytes) / 1_073_741_824
    print(String(format: "  CPU:        %.1f%%", snapshot.cpu.usagePercent))
    print(String(format: "  Memory:     %.1f / %.1f GB (%@)", usedGB, totalGB, snapshot.memory.pressure.rawValue))
    if let gpu = snapshot.gpu {
        print(String(format: "  GPU:        %.1f%%", gpu.usagePercent))
    } else {
        print("  GPU:        unavailable")
    }
    if let thermal = snapshot.thermal {
        print(String(format: "  Thermal:    %.1f °C (%@)", thermal.celsius, thermal.sensor))
    } else {
        print("  Thermal:    unavailable")
    }
    if let brightness = snapshot.brightness {
        print(String(format: "  Brightness: %.0f%%", brightness.level * 100))
    } else {
        print("  Brightness: unavailable")
    }
    print("  Network:    ↓ \(snapshot.network.bytesPerSecondIn) B/s  ↑ \(snapshot.network.bytesPerSecondOut) B/s")
}
for failure in result.failures {
    print("  [FAIL \(failure.collectorID)] \(failure.message)")
}

let hosts = NetworkAddressDetector.candidateHostAddresses()
print("Candidate host IPs: \(hosts.isEmpty ? "none" : hosts.joined(separator: ", "))")

let ports = PortMonitor().listeningPorts()
print("Listening ports: \(ports.count)")
for entry in ports.prefix(15) {
    let label = entry.project.map { " [\($0)]" } ?? ""
    print("  :\(entry.port) \(entry.transport.rawValue.uppercased()) pid=\(entry.pid) \(entry.processName)\(label)")
}
