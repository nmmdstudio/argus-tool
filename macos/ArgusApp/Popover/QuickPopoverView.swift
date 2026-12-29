import AppKit
import ArgusCore
import SwiftUI

/// The 360×560 quick-glance popover anchored to the menu-bar icon
/// (SYSTEM.md §3.2): header with status word, 2×3 metric grid, Needs attention,
/// up to five listening ports with inline stop confirmation, and a footer.
struct QuickPopoverView: View {
    @Bindable var runtime: AppRuntime
    let openDashboard: () -> Void

    var body: some View {
        VStack(spacing: ArgusTheme.Space.sm) {
            headerBar
            metricsPanel
            needsAttentionPanel
            listeningPanel
            footerBar
        }
        .padding(ArgusTheme.Space.md)
        .background(ArgusTheme.surfaceBase)
        .frame(width: 360, height: 560)
    }

    // MARK: Header (host + status word + compact dashboard button)

    private var hostStatus: ArgusStatusIndicator.State {
        if runtime.hostError != nil { return .down }
        return runtime.latestSnapshot != nil ? .ok : .unknown
    }

    private var headerBar: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text(runtime.hostName)
                    .font(.headline)
                ArgusStatusIndicator(state: hostStatus)
            }
            Spacer()
            Button("Dashboard", action: openDashboard)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }

    // MARK: 2×3 metrics grid

    private var metricsPanel: some View {
        let snap = runtime.latestSnapshot
        let recent = Array(runtime.history.suffix(60))
        return ArgusPanel(padding: ArgusTheme.Space.sm) {
            Grid(alignment: .topLeading, horizontalSpacing: ArgusTheme.Space.md, verticalSpacing: ArgusTheme.Space.sm) {
                GridRow {
                    ArgusMetric(
                        label: "CPU",
                        value: snap.map { String(format: "%.1f", $0.cpu.usagePercent) } ?? "—",
                        unit: "%",
                        detail: "Total",
                        hue: ArgusTheme.cpu,
                        series: recent.map(\.cpu.usagePercent)
                    )
                    memoryMetric(snap: snap, recent: recent)
                }
                GridRow {
                    ArgusMetric(
                        label: "GPU",
                        value: snap?.gpu.map { String(format: "%.1f", $0.usagePercent) } ?? "—",
                        unit: "%",
                        detail: "Integrated",
                        hue: ArgusTheme.gpu,
                        series: recent.compactMap(\.gpu?.usagePercent)
                    )
                    networkMetric(snap: snap, recent: recent)
                }
                GridRow {
                    ArgusMetric(
                        label: "Temp",
                        value: snap?.thermal.map { String(format: "%.1f", $0.celsius) } ?? "—",
                        unit: "°C",
                        detail: snap?.thermal?.sensor,
                        hue: ArgusTheme.temperature,
                        series: recent.compactMap(\.thermal?.celsius)
                    )
                    ArgusMetric(
                        label: "AI",
                        value: runtime.localAISnapshot?.primaryDecodeTokPerSec.map { String(format: "%.1f", $0) } ?? "—",
                        unit: "tok/s",
                        detail: runtime.localAISnapshot?.engines.first(where: { $0.isReachable })?.engine.rawValue ?? "No engine active",
                        hue: ArgusTheme.gpu
                    )
                }
            }
        }
    }

    private func memoryMetric(snap: SystemSnapshot?, recent: [SystemSnapshot]) -> some View {
        ArgusMetric(
            label: "Memory",
            value: snap.map { String(format: "%.0f", TelemetryFormat.memoryPercent($0.memory)) } ?? "—",
            unit: "%",
            detail: snap.map {
                "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) of \(TelemetryFormat.gigabytes($0.memory.totalBytes))"
            },
            hue: ArgusTheme.memory,
            series: recent.map { TelemetryFormat.memoryPercent($0.memory) },
            valueState: valueState(for: snap?.memory.pressure)
        )
    }

    private func networkMetric(snap: SystemSnapshot?, recent: [SystemSnapshot]) -> some View {
        let rate = snap.map { rateParts(bytes: $0.network.bytesPerSecondIn) } ?? (value: "—", unit: "")
        return ArgusMetric(
            label: "Network",
            value: rate.value,
            unit: rate.unit,
            detail: snap.map { "↑ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondOut))" },
            hue: ArgusTheme.network,
            series: recent.map { Double($0.network.bytesPerSecondIn) }
        )
    }

    private func valueState(for pressure: MemoryMetrics.Pressure?) -> ArgusTheme.ValueState {
        switch pressure {
        case .critical: .bad
        case .warning: .warn
        default: .normal
        }
    }

    /// Split a byte rate into value + unit so the unit can render a step lighter.
    private func rateParts(bytes: Int) -> (value: String, unit: String) {
        let value = Double(max(bytes, 0))
        if value < 1_048_576 {
            return (String(format: "%.0f", value / 1024), "KB/s")
        }
        return (String(format: "%.1f", value / 1_048_576), "MB/s")
    }

    // MARK: Needs attention (max 3 rows, or nothing)

    private var needsAttentionPanel: some View {
        ArgusPanel(padding: ArgusTheme.Space.sm) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text("Needs attention")
                    .font(.subheadline.weight(.semibold))
                if runtime.needsAttentionItems.isEmpty {
                    Text("Nothing needs you.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(Array(runtime.needsAttentionItems.prefix(3).enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .top, spacing: ArgusTheme.Space.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(ArgusTheme.warn)
                            Text(item)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Listening ports (max 5, hairline rows, inline stop confirm)

    private var listeningPanel: some View {
        ArgusPanel(padding: ArgusTheme.Space.sm) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Listening")
                        .font(.subheadline.weight(.semibold))
                    Text("\(runtime.ports.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.bottom, ArgusTheme.Space.xs)

                if runtime.ports.isEmpty {
                    Text("No listening sockets detected.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                        .frame(maxWidth: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(Array(runtime.ports.prefix(5).enumerated()), id: \.element.id) { index, entry in
                                if index > 0 {
                                    Divider()
                                }
                                portRow(entry)
                            }
                        }
                    }
                    .argusSoftScrollEdge()
                }

                if let message = runtime.lastActionMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.top, ArgusTheme.Space.xs)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func portRow(_ entry: PortEntry) -> some View {
        Group {
            if runtime.inlineConfirmStopPID == entry.pid {
                ArgusInlineConfirm(
                    name: entry.processName,
                    pid: entry.pid,
                    onStop: { runtime.stopPort(entry, confirmedSystem: true) },
                    onCancel: { runtime.inlineConfirmStopPID = nil }
                )
                .padding(.vertical, ArgusTheme.Space.xs)
            } else {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: ":\(entry.port)")
                        .font(.callout.monospaced().weight(.medium))
                        .frame(width: 52, alignment: .leading)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(entry.project ?? entry.processName)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Text(verbatim: "\(entry.processName) · pid \(entry.pid)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    ArgusNeutralTag(text: entry.transport == .tcp ? "TCP" : "UDP")
                    Button("Stop") {
                        runtime.inlineConfirmStopPID = entry.pid
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .buttonStyle(.plain)
                    .controlSize(.small)
                }
                .padding(.vertical, ArgusTheme.Space.xs)
            }
        }
    }

    // MARK: Footer

    private var footerBar: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            SettingsLink {
                Text("Settings")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Spacer()

            Button("Open Dashboard", action: openDashboard)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
    }
}
