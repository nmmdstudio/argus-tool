import ArgusCore
import Charts
import SwiftUI

/// Live benchmark capture and side-by-side baseline vs. candidate comparison
/// backed by `BenchmarkAnalyzer` and persisted in `MetricsStore` `app_config`.
/// Verdicts are words, not badges; deltas sit in one hairline-separated grid.
struct BenchmarksView: View {
    @Bindable var runtime: AppRuntime
    @State private var runName: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                recorderPanel

                if runtime.savedBenchmarks.count >= 2 {
                    comparisonPanel
                }

                savedRunsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Benchmarks")
    }

    // MARK: - Recorder

    private var recorderPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                HStack {
                    Text("Capture Benchmark Run")
                        .font(.headline)
                    Spacer()
                    if runtime.isRecordingBenchmark {
                        HStack(spacing: ArgusTheme.Space.xs) {
                            Rectangle()
                                .fill(ArgusTheme.bad)
                                .frame(width: 6, height: 6)
                            Text("\(runtime.activeBenchmarkSamples.count) samples")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                HStack(spacing: ArgusTheme.Space.sm) {
                    TextField("Run name (e.g. Idle baseline, Xcode build)", text: $runName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(runtime.isRecordingBenchmark)

                    if runtime.isRecordingBenchmark {
                        Button("Stop & Save") {
                            runtime.stopBenchmark()
                            runName = ""
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button("Start Recording") {
                            runtime.startBenchmark(name: runName)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }

                HStack(spacing: ArgusTheme.Space.sm) {
                    Button("Capture 1 h Window") {
                        runtime.captureHistoryAsBenchmark(name: runName, window: .oneHour)
                        runName = ""
                    }
                    .controlSize(.small)

                    Button("Capture 24 h Window") {
                        runtime.captureHistoryAsBenchmark(name: runName, window: .twentyFourHours)
                        runName = ""
                    }
                    .controlSize(.small)

                    if let message = runtime.lastActionMessage {
                        Spacer()
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: - Comparison

    private var comparisonPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                HStack {
                    Text("Compare Runs")
                        .font(.headline)
                    Spacer()
                    if let delta = runtime.benchmarkDelta {
                        Text(verdictWord(delta.verdict))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(verdictColor(delta.verdict))
                    }
                }

                HStack(spacing: ArgusTheme.Space.md) {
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
                    deltaGrid(delta)

                    Chart(comparisonBars(for: delta)) { item in
                        BarMark(
                            x: .value("Metric", item.metric),
                            y: .value("CPU %", item.value)
                        )
                        .foregroundStyle(by: .value("Run", item.series))
                        .position(by: .value("Run", item.series))
                    }
                    .chartYScale(domain: 0...100)
                    .chartYAxis {
                        AxisMarks(values: [0.0, 50.0, 100.0])
                    }
                    .chartForegroundStyleScale([
                        "Baseline": Color.secondary.opacity(0.65),
                        "Candidate": ArgusTheme.cpu,
                    ])
                    .frame(height: 180)
                } else {
                    Text("Select two different benchmark runs to compare.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Four delta columns separated by hairlines — one flat grid, no nested
    /// rounded boxes.
    private func deltaGrid(_ delta: BenchmarkDelta) -> some View {
        HStack(spacing: 0) {
            deltaColumn(
                title: "CPU avg",
                value: signedPercent(delta.cpuAvgDeltaPct),
                detail: "\(String(format: "%.1f", delta.baseline.metrics.cpuAvg)) → \(String(format: "%.1f", delta.candidate.metrics.cpuAvg))",
                state: deltaState(delta.cpuAvgDeltaPct, tolerance: 2.0)
            )
            verticalHairline
            deltaColumn(
                title: "CPU p95",
                value: signedPercent(delta.cpuP95DeltaPct),
                detail: "\(String(format: "%.1f", delta.baseline.metrics.cpuP95)) → \(String(format: "%.1f", delta.candidate.metrics.cpuP95))",
                state: deltaState(delta.cpuP95DeltaPct, tolerance: 2.0)
            )
            verticalHairline
            deltaColumn(
                title: "Peak RAM",
                value: signedPercent(delta.memoryPeakDeltaPct),
                detail: "\(TelemetryFormat.gigabytes(delta.baseline.metrics.memoryPeakBytes)) → \(TelemetryFormat.gigabytes(delta.candidate.metrics.memoryPeakBytes))",
                state: deltaState(delta.memoryPeakDeltaPct, tolerance: 3.0)
            )
            verticalHairline
            deltaColumn(
                title: "Thermal peak",
                value: delta.thermalPeakDeltaC.map { String(format: "%+.1f °C", $0) } ?? "—",
                detail: thermalDetail(delta),
                state: thermalState(delta.thermalPeakDeltaC)
            )
        }
    }

    private var verticalHairline: some View {
        Rectangle()
            .fill(ArgusTheme.hairline)
            .frame(width: 1, height: 48)
    }

    private func deltaColumn(
        title: String,
        value: String,
        detail: String,
        state: ArgusTheme.ValueState
    ) -> some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.medium))
                .foregroundStyle(state.color)
            Text(detail)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ArgusTheme.Space.sm)
    }

    // MARK: - Saved runs

    private var savedRunsPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Saved Benchmarks")
                        .font(.subheadline.weight(.semibold))
                    Text("\(runtime.savedBenchmarks.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }

                if runtime.savedBenchmarks.isEmpty {
                    Text("Record a live run or capture a stored 1 h / 24 h SQLite window to start comparing performance.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity)
                } else {
                    ForEach(runtime.savedBenchmarks) { run in
                        HStack(spacing: ArgusTheme.Space.md) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(run.name)
                                    .font(.callout.weight(.medium))
                                Text(
                                    "\(run.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(run.sampleCount) samples · \(Int(run.metrics.durationSeconds.rounded())) s"
                                )
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 0) {
                                Text(
                                    "CPU \(String(format: "%.1f%%", run.metrics.cpuAvg)) · p95 \(String(format: "%.1f%%", run.metrics.cpuP95))"
                                )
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
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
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
            BarDatum(metric: "CPU avg", series: "Baseline", value: delta.baseline.metrics.cpuAvg),
            BarDatum(metric: "CPU avg", series: "Candidate", value: delta.candidate.metrics.cpuAvg),
            BarDatum(metric: "CPU p95", series: "Baseline", value: delta.baseline.metrics.cpuP95),
            BarDatum(metric: "CPU p95", series: "Candidate", value: delta.candidate.metrics.cpuP95),
            BarDatum(metric: "CPU max", series: "Baseline", value: delta.baseline.metrics.cpuMax),
            BarDatum(metric: "CPU max", series: "Candidate", value: delta.candidate.metrics.cpuMax),
        ]
    }

    private func verdictWord(_ verdict: BenchmarkVerdict) -> String {
        switch verdict {
        case .improved: "Improved"
        case .regressed: "Regressed"
        case .neutral: "Neutral"
        }
    }

    private func verdictColor(_ verdict: BenchmarkVerdict) -> Color {
        switch verdict {
        case .improved: ArgusTheme.ok
        case .regressed: ArgusTheme.bad
        case .neutral: .secondary
        }
    }

    private func deltaState(_ value: Double, tolerance: Double) -> ArgusTheme.ValueState {
        if value > tolerance { return .bad }
        if value < -tolerance { return .good }
        return .normal
    }

    private func thermalState(_ value: Double?) -> ArgusTheme.ValueState {
        guard let value else { return .normal }
        if value > 2.0 { return .bad }
        if value < -2.0 { return .good }
        return .normal
    }

    private func signedPercent(_ value: Double) -> String {
        String(format: "%+.1f%%", value)
    }

    private func thermalDetail(_ delta: BenchmarkDelta) -> String {
        let base = delta.baseline.metrics.thermalPeakC.map { String(format: "%.1f °C", $0) } ?? "—"
        let candidate = delta.candidate.metrics.thermalPeakC.map { String(format: "%.1f °C", $0) } ?? "—"
        return "\(base) → \(candidate)"
    }
}
