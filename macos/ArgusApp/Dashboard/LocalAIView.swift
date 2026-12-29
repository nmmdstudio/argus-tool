import ArgusCore
import SwiftUI

/// Local AI Station (`SYSTEM.md` §8, Milestone 9): engine reachability, live
/// decode/prefill tok/s, TTFT, resident models (quant in mono), bottleneck
/// line, inline unload confirmation, and fixed-prompt speed-test history.
struct LocalAIView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                enginesPanel
                speedTestsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Local AI")
    }

    // MARK: - Headline metrics

    private var summaryPanel: some View {
        let snap = runtime.localAISnapshot
        let primaryEngine = snap?.engines.first { $0.isReachable && $0.decodeTokPerSec != nil }
            ?? snap?.engines.first { $0.isReachable }
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                        count: 3
                    ),
                    spacing: ArgusTheme.Space.lg
                ) {
                    ArgusMetric(
                        label: "Decode",
                        value: snap?.primaryDecodeTokPerSec.map { String(format: "%.1f", $0) } ?? "—",
                        unit: "tok/s",
                        detail: primaryEngine?.engine.rawValue ?? "No engine active",
                        hue: ArgusTheme.gpu
                    )
                    ArgusMetric(
                        label: "TTFT",
                        value: primaryEngine?.ttftMs.map { String(format: "%.0f", $0) } ?? "—",
                        unit: "ms",
                        detail: primaryEngine?.prefillTokPerSec.map {
                            String(format: "Prefill %.0f tok/s", $0)
                        } ?? "Run speed test to measure"
                    )
                    ArgusMetric(
                        label: "VRAM",
                        value: snap.map {
                            String(format: "%.1f", Double($0.totalVramBytes) / 1_073_741_824)
                        } ?? "—",
                        unit: "GB",
                        detail: snap.map { "\($0.activeModelCount) resident" } ?? "0 resident"
                    )
                }

                if let bottleneck = snap?.bottleneckSummary {
                    Divider()
                    HStack(spacing: ArgusTheme.Space.sm) {
                        ArgusStatusIndicator(state: .warn)
                        Text(bottleneck)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Engines & resident models

    private var enginesPanel: some View {
        let engines = runtime.localAISnapshot?.engines ?? []
        let reachable = engines.filter(\.isReachable)
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Engines & Resident Models")
                        .font(.subheadline.weight(.semibold))
                    Text("\(reachable.count) / \(engines.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshLocalAI() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if reachable.isEmpty {
                    Text("No local inference engine detected on localhost (Ollama, llama.cpp, LM Studio, MLX, or vLLM).")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(reachable.enumerated()), id: \.element.id) { index, status in
                        if index > 0 {
                            Divider()
                        }
                        engineSection(status)
                    }
                }
            }
        }
    }

    private func engineSection(_ status: LocalAIEngineStatus) -> some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
            HStack(spacing: ArgusTheme.Space.sm) {
                Text(status.engine.rawValue)
                    .font(.callout.weight(.semibold))
                ArgusStatusIndicator(state: status.bottleneck == .none ? .ok : .warn)
                Text(verbatim: status.endpoint)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                Spacer()
                if let decode = status.decodeTokPerSec {
                    Text(String(format: "%.1f tok/s", decode))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if let cache = status.promptCacheHitRatio {
                    ArgusNeutralTag(text: String(format: "Cache %.0f%%", cache * 100))
                }
            }

            if status.models.isEmpty {
                Text("No models loaded.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(status.models) { model in
                    modelRow(model, engine: status.engine)
                }
            }
        }
        .padding(.vertical, ArgusTheme.Space.sm)
    }

    private func modelRow(_ model: LocalAIResidentModel, engine: LocalAIEngineKind) -> some View {
        Group {
            if runtime.inlineConfirmUnloadModel == model.id {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: "Unload \(model.name)?")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Button("Unload") {
                        runtime.unloadLocalAIModel(engine: engine, model: model.name)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    Button("Cancel") {
                        runtime.inlineConfirmUnloadModel = nil
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
            } else {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(model.name)
                        .font(.callout)
                        .lineLimit(1)
                    if let quant = model.quant {
                        Text(verbatim: quant)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let ctxUsed = model.contextUsed, let ctxLen = model.contextLength, ctxLen > 0 {
                        Text(verbatim: "\(ctxUsed)/\(ctxLen) ctx")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Text(TelemetryFormat.gigabytes(model.vramBytes ?? model.sizeBytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .trailing)

                    if engine == .ollama {
                        Button("Speed Test") {
                            runtime.runLocalAISpeedTest(engine: engine, model: model.name)
                        }
                        .controlSize(.small)
                        .disabled(runtime.isRunningSpeedTest)

                        Button("Unload") {
                            runtime.inlineConfirmUnloadModel = model.id
                        }
                        .foregroundStyle(ArgusTheme.bad)
                        .buttonStyle(.plain)
                        .font(.caption)
                    }
                }
                .padding(.vertical, ArgusTheme.Space.xs)
                .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
            }
        }
    }

    // MARK: - Speed test history

    private var speedTestsPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Speed Test History")
                        .font(.subheadline.weight(.semibold))
                    Text("\(runtime.speedTestHistory.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    if runtime.isRunningSpeedTest {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if runtime.speedTestHistory.isEmpty {
                    Text("No speed tests recorded yet. Fixed-prompt runs measure decode tok/s, prefill tok/s, and TTFT.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(runtime.speedTestHistory.prefix(10).enumerated()), id: \.element.id) { index, result in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            Text(result.model)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            ArgusNeutralTag(text: result.engine.rawValue)
                            Text(result.machineName)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1f tok/s", result.decodeTokPerSec))
                                .font(.caption.monospacedDigit())
                            Text(String(format: "TTFT %.0f ms", result.ttftMs))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(TelemetryFormat.relativeTime(from: result.timestamp))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 64, alignment: .trailing)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                    }
                }
            }
        }
    }
}
