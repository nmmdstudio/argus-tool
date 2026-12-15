import ArgusCore
import Foundation

// argus-probe — M1 CLI test harness (ROADMAP M1 exit criteria): print live 1s
// metrics, persist to SQLite, run rollups, and export valid CSV/JSON — all
// without booting Argus.app.

let collectors: [any Collector] = [
    CpuMemoryCollector(),
    GpuNpuThermalCollector(),
    NetworkBrightnessCollector(),
]
let bus = CollectorBus(collectors: collectors)
let store = MetricsStore()

// TODO(M1): loop this at a 1s cadence with live output (Ctrl-C to stop).
let result = await bus.runOnce()

print("argus-probe: \(result.samples.count) sample(s), \(result.failures.count) failure(s)")
for sample in result.samples {
    print("  \(sample.payload)")
}
for failure in result.failures {
    print("  [\(failure.collectorID)] \(failure.message)")
}
if result.samples.isEmpty {
    print("No collectors implemented yet — see TODO(M1) markers in Sources/ArgusCore/Collectors/.")
}

for sample in result.samples {
    await store.append(sample)
}
let buffered = await store.bufferedCount
print("MetricsStore buffered: \(buffered) sample(s)")

// TODO(M1): once GRDB lands (Package.swift TODO):
//   - flush the buffer into SQLite (WAL) each cycle
//   - run 1m/15m rollups + 24h raw pruning (ADR-003)
//   - exercise MetricsExporter.csv/json against real history before exit-criteria review.
