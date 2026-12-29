import ArgusCore
import Charts
import SwiftUI

/// Live benchmark capture and side-by-side baseline vs. candidate comparison
/// backed by `BenchmarkAnalyzer` and persisted in `MetricsStore` `app_config`.
struct BenchmarksView: View {
    @Bindable var runtime: AppRuntime
    @State private var runName: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                recorderCard

                if runtime.savedBenchmarks.count >= 2 {
                    comparisonCard
                }

                savedRunsCard
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Benchmarks")
    }

    // MARK: - Recorder

    private var recorderCard: some View {
        ArgusContentCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Capture Benchmark Run")
                        .font(.headline)
                    Spacer()
                    if runtime.isRecordingBenchmark {
                        Label("\(runtime.activeBenchmarkSamples.count) samples", systemImage: "record.circle")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.red)
                    }
                }

                HStack(spacing: 10) {
                    TextField("Run name (e.g. Idle baseline, Xcode build)", text: $runName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(runtime.isRecordingBenchmark)

                    if runtime.isRecordingBenchmark {
                        Button("Stop & Save") {
                            runtime.stopBenchmark()
                            runName = ""
                        }
                        .argusGlassButtonStyle(prominent: true)
                    } else {
                        Button("Start Recording") {
                            runtime.startBenchmark(name: runName)
                        }
                        .argusGlassButtonStyle(prominent: true)
                    }
                }

                HStack(spacing: 8) {
                    Button("Capture 1h Window") {
                        runtime.captureHistoryAsBenchmark(name: runName, window: .oneHour)
                        runName = ""
                    }
                    .argusGlassButtonStyle(prominent: false)
                    .controlSize(.small)

                    Button("Capture 24h Window") {
                        runtime.captureHistoryAsBenchmark(name: runName, window: .twentyFourHours)
                        runName = ""
                    }
                    .argusGlassButtonStyle(prominent: false)
                    .controlSize(.small)

                    if let msg = runtime.lastActionMessage {
                        Spacer()
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: - Side-by-side comparison

    private var comparisonCard: some View {
        ArgusContentCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Compare Runs")
                        .font(.headline)
                    Spacer()
                    if let delta = runtime.benchmarkDelta {
                        verdictBadge(delta.verdict)
                    }
                }

                HStack(spacing: 12) {
                    Picker("Baseline", selection: $runtime.selectedBaselineID) {
                        ForEach(runtime.savedBenchmarks) { run in
                            Text(run.name).tag(UUID?.some(run.id))
                        }
                    }
                    Picker("Candidate", selection: $runtime.selectedCandidateID) {
                        ForEach(runtime.savedBenchmarks) { run in
                            Text(run.name).tag(UUID?.some(run.id))
                        }
                    }
                }

                if let delta = runtime.benchmarkDelta {
                    HStack(spacing: 12) {
                        deltaTile(
                            title: "CPU Avg",
                            value: signedPercent(delta.cpuAvgDeltaPct),
                            detail: "\(String(format: "%.1f%%", delta.baseline.metrics.cpuAvg)) → \(String(format: "%.1f%%", delta.candidate.metrics.cpuAvg))",
                            tint: deltaColor(delta.cpuAvgDeltaPct, tolerance: 2.0)
                        )
                        deltaTile(
                            title: "CPU P95",
                            value: signedPercent(delta.cpuP95DeltaPct),
                            detail: "\(String(format: "%.1f%%", delta.baseline.metrics.cpuP95)) → \(String(format: "%.1f%%", delta.candidate.metrics.cpuP95))",
                            tint: deltaColor(delta.cpuP95DeltaPct, tolerance: 2.0)
                        )
                        deltaTile(
                            title: "Peak RAM",
                            value: signedPercent(delta.memoryPeakDeltaPct),
                            detail: "\(TelemetryFormat.gigabytes(delta.baseline.metrics.memoryPeakBytes)) → \(TelemetryFormat.gigabytes(delta.candidate.metrics.memoryPeakBytes))",
                            tint: deltaColor(delta.memoryPeakDeltaPct, tolerance: 3.0)
                        )
                        deltaTile(
                            title: "Thermal Peak",
                            value: delta.thermalPeakDeltaC.map { String(format: "%+.1f °C", $0) } ?? "—",
                            detail: thermalDetail(delta),
                            tint: thermalColor(delta.thermalPeakDeltaC)
                        )
                    }

                    Chart(comparisonBars(for: delta)) { item in
                        BarMark(
                            x: .value("Metric", item.metric),
                            y: .value("CPU %", item.value)
                        )
                        .foregroundStyle(by: .value("Run", item.series))
                        .position(by: .value("Run", item.series))
                    }
                    .chartYScale(domain: 0...100)
                    .chartForegroundStyleScale([
                        "Baseline": Color.secondary.opacity(0.65),
                        "Candidate": ArgusPalette.cpu,
                    ])
                    .frame(height: 190)
                } else {
                    Text("Select two different benchmark runs to compare.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Saved runs

    private var savedRunsCard: some View {
        ArgusContentCard(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Saved Benchmarks (\(runtime.savedBenchmarks.count))")
                    .font(.headline)

                if runtime.savedBenchmarks.isEmpty {
                    ContentUnavailableView(
                        "No Benchmarks Yet",
                        systemImage: "chart.bar.xaxis",
                        description: Text("Record a live run or capture a stored 1h/24h SQLite window to start comparing performance.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 140)
                } else {
                    ForEach(runtime.savedBenchmarks) { run in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(run.name)
                                    .font(.callout.weight(.semibold))
                                Text("\(run.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(run.sampleCount) sample(s) · \(Int(run.metrics.durationSeconds.rounded()))s")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("CPU \(String(format: "%.1f%%", run.metrics.cpuAvg)) (p95 \(String(format: "%.1f%%", run.metrics.cpuP95)))")
                                    .font(.caption.monospacedDigit())
                                Text("Peak RAM \(TelemetryFormat.gigabytes(run.metrics.memoryPeakBytes))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Button(role: .destructive) {
                                runtime.deleteBenchmark(id: run.id)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Delete benchmark")
                        }
                        if run.id != runtime.savedBenchmarks.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private struct BarDatum: Identifiable {
        let id = UUID()
        let metric: String
        let series: String
        let value: Double
    }

    private func comparisonBars(for delta: BenchmarkDelta) -> [BarDatum] {
        [
            BarDatum(metric: "CPU Avg", series: "Baseline", value: delta.baseline.metrics.cpuAvg),
            BarDatum(metric: "CPU Avg", series: "Candidate", value: delta.candidate.metrics.cpuAvg),
            BarDatum(metric: "CPU P95", series: "Baseline", value: delta.baseline.metrics.cpuP95),
            BarDatum(metric: "CPU P95", series: "Candidate", value: delta.candidate.metrics.cpuP95),
            BarDatum(metric: "CPU Max", series: "Baseline", value: delta.baseline.metrics.cpuMax),
            BarDatum(metric: "CPU Max", series: "Candidate", value: delta.candidate.metrics.cpuMax),
        ]
    }

    private func verdictBadge(_ verdict: BenchmarkVerdict) -> some View {
        let label: String
        let color: Color
        switch verdict {
        case .improved:
            label = "IMPROVED"
            color = .green
        case .regressed:
            label = "REGRESSED"
            color = .red
        case .neutral:
            label = "NEUTRAL"
            color = .secondary
        }
        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
    }

    private func deltaTile(title: String, value: String, detail: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
                .foregroundStyle(tint)
            Text(detail)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func signedPercent(_ value: Double) -> String {
        String(format: "%+.1f%%", value)
    }

    private func deltaColor(_ value: Double, tolerance: Double) -> Color {
        if value > tolerance { return .red }
        if value < -tolerance { return .green }
        return .primary
    }

    private func thermalDetail(_ delta: BenchmarkDelta) -> String {
        let base = delta.baseline.metrics.thermalPeakC.map { String(format: "%.1f°C", $0) } ?? "—"
        let cand = delta.candidate.metrics.thermalPeakC.map { String(format: "%.1f°C", $0) } ?? "—"
        return "\(base) → \(cand)"
    }

    private func thermalColor(_ value: Double?) -> Color {
        guard let value else { return .secondary }
        if value > 2.0 { return .red }
        if value < -2.0 { return .green }
        return .primary
    }
}
