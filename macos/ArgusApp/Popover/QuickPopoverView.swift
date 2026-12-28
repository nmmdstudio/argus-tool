import AppKit
import ArgusCore
import Charts
import SwiftUI

/// The 360×560 quick-glance popover anchored to the menu-bar icon.
/// Functional chrome uses Liquid Glass (macOS 26+) / Material fallback;
/// metric cards and port rows stay crisp and solid for legibility.
struct QuickPopoverView: View {
    @Bindable var runtime: AppRuntime
    let openDashboard: () -> Void

    var body: some View {
        ZStack {
            ArgusMacAmbientBackground()

            VStack(spacing: 12) {
                headerBar
                metricsGrid
                portsSection
                footerBar
            }
            .padding(14)
        }
        .frame(width: 360, height: 560)
        .alert(
            "Stop System Process?",
            isPresented: Binding(
                get: { runtime.pendingSystemStop != nil },
                set: { if !$0 { runtime.pendingSystemStop = nil } }
            ),
            presenting: runtime.pendingSystemStop
        ) { entry in
            Button("Stop \(entry.processName)", role: .destructive) {
                runtime.stopPort(entry, confirmedSystem: true)
            }
            Button("Cancel", role: .cancel) {
                runtime.pendingSystemStop = nil
            }
        } message: { entry in
            Text("\(entry.processName) (PID \(entry.pid), port \(entry.port)) looks like a system or desktop process. Send SIGTERM anyway?")
        }
    }

    private var headerBar: some View {
        ArgusGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Label("Argus", systemImage: "gauge.with.dots.needle.67percent")
                    .font(.headline)

                if runtime.isHostModeEnabled {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.green)
                            .frame(width: 6, height: 6)
                        Text(runtime.connectedViewers > 0 ? "Live · \(runtime.connectedViewers)" : "Host")
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .argusGlassSurface(in: Capsule(), tint: .green)
                }

                if !runtime.outdatedPackages.isEmpty {
                    Button {
                        openDashboard()
                    } label: {
                        Label("\(runtime.outdatedPackages.count)", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .argusGlassSurface(in: Capsule(), tint: .orange, interactive: true)
                    .help("\(runtime.outdatedPackages.count) outdated Homebrew package(s)")
                }

                Spacer()

                Button("Dashboard") {
                    openDashboard()
                }
                .argusGlassButtonStyle(prominent: true)
                .controlSize(.small)
            }
        }
    }

    private var metricsGrid: some View {
        let recent = Array(runtime.history.suffix(60))
        return Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                PopoverMetricCard(
                    title: "CPU",
                    value: runtime.latestSnapshot.map { String(format: "%.1f%%", $0.cpu.usagePercent) } ?? "—",
                    subtitle: "Total utilization",
                    tint: ArgusPalette.cpu,
                    series: recent.enumerated().map { (idx: $0.offset, value: $0.element.cpu.usagePercent) }
                )

                PopoverMetricCard(
                    title: "Memory",
                    value: runtime.latestSnapshot.map { String(format: "%.0f%%", TelemetryFormat.memoryPercent($0.memory)) } ?? "—",
                    subtitle: runtime.latestSnapshot.map {
                        "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) / \(TelemetryFormat.gigabytes($0.memory.totalBytes))"
                    } ?? "—",
                    tint: ArgusPalette.memoryPressure(runtime.latestSnapshot?.memory.pressure),
                    series: recent.enumerated().map { (idx: $0.offset, value: TelemetryFormat.memoryPercent($0.element.memory)) }
                )
            }

            GridRow {
                PopoverSimpleCard(
                    title: "Network",
                    primary: runtime.latestSnapshot.map { "↓ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondIn))" } ?? "↓ —",
                    secondary: runtime.latestSnapshot.map { "↑ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondOut))" } ?? "↑ —",
                    symbol: "arrow.up.arrow.down",
                    tint: ArgusPalette.netDownload
                )

                PopoverSimpleCard(
                    title: "Sensors",
                    primary: runtime.latestSnapshot?.thermal.map { String(format: "%.1f °C", $0.celsius) } ?? "Temp —",
                    secondary: gpuAndBrightnessLine,
                    symbol: "thermometer.medium",
                    tint: ArgusPalette.thermal
                )
            }
        }
    }

    private var gpuAndBrightnessLine: String {
        let gpu = runtime.latestSnapshot?.gpu.map { String(format: "GPU %.0f%%", $0.usagePercent) } ?? "GPU —"
        if let brightness = runtime.latestSnapshot?.brightness {
            return String(format: "%@ · ☀ %.0f%%", gpu, brightness.level * 100)
        }
        return gpu
    }

    private var portsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Listening Ports")
                    .font(.subheadline.weight(.semibold))
                Text("\(runtime.ports.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                Spacer()
            }

            if let msg = runtime.lastActionMessage {
                Text(msg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            ScrollView {
                LazyVStack(spacing: 6) {
                    if runtime.ports.isEmpty {
                        Text("No listening sockets detected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(runtime.ports.prefix(40)) { entry in
                            ArgusContentCard(padding: 8) {
                                HStack(spacing: 8) {
                                    Text(":\(entry.port)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 54, alignment: .leading)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(entry.project ?? entry.processName)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Text("\(entry.processName) · \(entry.transport.rawValue.uppercased()) · pid \(entry.pid)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    Button {
                                        runtime.stopPort(entry)
                                    } label: {
                                        Image(systemName: "stop.circle.fill")
                                            .foregroundStyle(.red.opacity(0.85))
                                    }
                                    .buttonStyle(.plain)
                                    .help("Send SIGTERM to \(entry.processName)")
                                }
                            }
                        }
                    }
                }
            }
            .argusSoftScrollEdge()
        }
        .frame(maxHeight: .infinity)
    }

    private var footerBar: some View {
        ArgusGlassContainer(spacing: 8) {
            HStack {
                Toggle("Host Mode", isOn: Binding(
                    get: { runtime.isHostModeEnabled },
                    set: { runtime.setHostMode(enabled: $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .argusGlassSurface(in: Capsule())

                Spacer()

                Button("Quit") {
                    runtime.shutdown()
                    NSApp.terminate(nil)
                }
                .argusGlassButtonStyle(prominent: false)
                .controlSize(.small)
            }
        }
    }
}

private struct PopoverMetricCard: View {
    let title: String
    let value: String
    let subtitle: String
    let tint: Color
    let series: [(idx: Int, value: Double)]

    var body: some View {
        ArgusContentCard(padding: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(value)
                        .font(.title3.monospacedDigit().weight(.semibold))
                }
                Chart(series, id: \.idx) { point in
                    AreaMark(
                        x: .value("T", point.idx),
                        y: .value(title, point.value)
                    )
                    .foregroundStyle(tint.opacity(0.18))
                    LineMark(
                        x: .value("T", point.idx),
                        y: .value(title, point.value)
                    )
                    .foregroundStyle(tint)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                .chartYScale(domain: 0...100)
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .frame(height: 36)

                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct PopoverSimpleCard: View {
    let title: String
    let primary: String
    let secondary: String
    let symbol: String
    let tint: Color

    var body: some View {
        ArgusContentCard(padding: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(tint)
                Text(primary)
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .lineLimit(1)
                Text(secondary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
