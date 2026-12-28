import AppKit
import ArgusCore
import Charts
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The 1200×800 main dashboard window: live overview charts, hardware breakdown,
/// port monitor, and Tier 1 Host Mode QR pairing.
struct DashboardView: View {
    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case hardware = "Hardware"
        case ports = "Ports"
        case remote = "Remote / Host"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .overview: "chart.xyaxis.line"
            case .hardware: "cpu"
            case .ports: "network.badge.shield.half.filled"
            case .remote: "iphone.radiowaves.left.and.right"
            }
        }
    }

    @Bindable var runtime: AppRuntime
    @State private var selection: Section = .overview
    @State private var portQuery: String = ""
    @State private var copiedJSON: Bool = false

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $selection) { section in
                Label(section.rawValue, systemImage: section.symbol)
                    .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 210)
            .navigationTitle("Argus")
        } detail: {
            Group {
                switch selection {
                case .overview:
                    overviewContent
                case .hardware:
                    hardwareContent
                case .ports:
                    portsContent
                case .remote:
                    remoteContent
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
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

    private var overviewContent: some View {
        let series = Array(runtime.history.suffix(120))
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    SummaryTile(
                        title: "CPU Usage",
                        value: runtime.latestSnapshot.map { String(format: "%.1f%%", $0.cpu.usagePercent) } ?? "—",
                        detail: "System total",
                        symbol: "cpu",
                        tint: .blue
                    )
                    SummaryTile(
                        title: "Memory",
                        value: runtime.latestSnapshot.map { TelemetryFormat.gigabytes($0.memory.usedBytes) } ?? "—",
                        detail: runtime.latestSnapshot.map {
                            "of \(TelemetryFormat.gigabytes($0.memory.totalBytes)) · \($0.memory.pressure.rawValue)"
                        } ?? "Waiting for sample",
                        symbol: "memorychip",
                        tint: runtime.latestSnapshot?.memory.pressure == .critical ? .red : (runtime.latestSnapshot?.memory.pressure == .warning ? .orange : .green)
                    )
                    SummaryTile(
                        title: "Network",
                        value: runtime.latestSnapshot.map { "↓ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondIn))" } ?? "—",
                        detail: runtime.latestSnapshot.map { "↑ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondOut))" } ?? "—",
                        symbol: "arrow.up.arrow.down",
                        tint: .teal
                    )
                    SummaryTile(
                        title: "Listening Ports",
                        value: "\(runtime.ports.count)",
                        detail: runtime.isHostModeEnabled ? "Host Mode active (\(runtime.connectedViewers) viewer)" : "Host Mode off",
                        symbol: "dot.radiowaves.left.and.right",
                        tint: runtime.isHostModeEnabled ? .green : .secondary
                    )
                }

                ChartCard(title: "CPU & Memory Utilization (%)") {
                    Chart {
                        ForEach(Array(series.enumerated()), id: \.offset) { idx, snap in
                            LineMark(
                                x: .value("Time", idx),
                                y: .value("CPU %", snap.cpu.usagePercent),
                                series: .value("Metric", "CPU")
                            )
                            .foregroundStyle(.blue)
                            .lineStyle(StrokeStyle(lineWidth: 2))

                            LineMark(
                                x: .value("Time", idx),
                                y: .value("Memory %", TelemetryFormat.memoryPercent(snap.memory)),
                                series: .value("Metric", "Memory")
                            )
                            .foregroundStyle(.orange)
                            .lineStyle(StrokeStyle(lineWidth: 2))
                        }
                    }
                    .chartYScale(domain: 0...100)
                    .chartXAxis(.hidden)
                    .chartLegend(position: .top)
                    .frame(height: 220)
                }

                ChartCard(title: "Network Throughput (bytes/sec)") {
                    Chart {
                        ForEach(Array(series.enumerated()), id: \.offset) { idx, snap in
                            AreaMark(
                                x: .value("Time", idx),
                                y: .value("Download", snap.network.bytesPerSecondIn),
                                series: .value("Direction", "Download")
                            )
                            .foregroundStyle(.teal.opacity(0.2))
                            LineMark(
                                x: .value("Time", idx),
                                y: .value("Download", snap.network.bytesPerSecondIn),
                                series: .value("Direction", "Download")
                            )
                            .foregroundStyle(.teal)

                            LineMark(
                                x: .value("Time", idx),
                                y: .value("Upload", snap.network.bytesPerSecondOut),
                                series: .value("Direction", "Upload")
                            )
                            .foregroundStyle(.purple)
                        }
                    }
                    .chartXAxis(.hidden)
                    .chartLegend(position: .top)
                    .frame(height: 180)
                }
            }
            .padding(24)
        }
        .navigationTitle("Overview")
    }

    private var hardwareContent: some View {
        ScrollView {
            let snap = runtime.latestSnapshot
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                SummaryTile(
                    title: "CPU",
                    value: snap.map { String(format: "%.1f%%", $0.cpu.usagePercent) } ?? "—",
                    detail: "Mach HOST_CPU_LOAD_INFO",
                    symbol: "cpu",
                    tint: .blue
                )
                SummaryTile(
                    title: "Memory",
                    value: snap.map { "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) / \(TelemetryFormat.gigabytes($0.memory.totalBytes))" } ?? "—",
                    detail: "Pressure: \(snap?.memory.pressure.rawValue ?? "—")",
                    symbol: "memorychip",
                    tint: .orange
                )
                SummaryTile(
                    title: "GPU",
                    value: snap?.gpu.map { String(format: "%.1f%%", $0.usagePercent) } ?? "Unavailable",
                    detail: "User-space IOAccelerator",
                    symbol: "display",
                    tint: .indigo
                )
                SummaryTile(
                    title: "NPU (ANE)",
                    value: snap?.npu.map { String(format: "%.1f%%", $0.usagePercent) } ?? "Unavailable",
                    detail: "Planned via helper/IOReport (Phase 2)",
                    symbol: "brain",
                    tint: .purple
                )
                SummaryTile(
                    title: "Thermal",
                    value: snap?.thermal.map { String(format: "%.1f °C", $0.celsius) } ?? "Unavailable",
                    detail: snap?.thermal?.sensor ?? "IOHIDEventSystem",
                    symbol: "thermometer.medium",
                    tint: .red
                )
                SummaryTile(
                    title: "Display Brightness",
                    value: snap?.brightness.map { String(format: "%.0f%%", $0.level * 100) } ?? "Unavailable",
                    detail: "Primary display",
                    symbol: "sun.max",
                    tint: .yellow
                )
            }
            .padding(24)
        }
        .navigationTitle("Hardware")
    }

    private var filteredPorts: [PortEntry] {
        let query = portQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return runtime.ports }
        return runtime.ports.filter { entry in
            "\(entry.port)".contains(query)
                || entry.processName.lowercased().contains(query)
                || (entry.project?.lowercased().contains(query) ?? false)
                || entry.transport.rawValue.contains(query)
        }
    }

    private var portsContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let message = runtime.lastActionMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
            }

            List(filteredPorts) { entry in
                HStack(spacing: 12) {
                    Text(":\(entry.port)")
                        .font(.body.monospacedDigit().weight(.semibold))
                        .frame(width: 72, alignment: .leading)

                    Text(entry.transport.rawValue.uppercased())
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.project ?? entry.processName)
                            .font(.body.weight(.medium))
                        Text(entry.processName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text("PID \(entry.pid)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                    Button("Stop", role: .destructive) {
                        runtime.stopPort(entry)
                    }
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
            .searchable(text: $portQuery, prompt: "Filter by port, process, or project")
        }
        .navigationTitle("Ports")
    }

    private var remoteContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Enable Host Mode (Tier 1 LAN & Tailscale)", isOn: Binding(
                        get: { runtime.isHostModeEnabled },
                        set: { runtime.setHostMode(enabled: $0) }
                    ))
                    .font(.headline)

                    Toggle("Allow paired viewers to stop dev servers (RW)", isOn: Binding(
                        get: { runtime.allowRemoteStop },
                        set: { runtime.setAllowRemoteStop($0) }
                    ))
                    .disabled(!runtime.isHostModeEnabled)

                    Text("Tailscale / WireGuard works transparently over the same TLS WebSocket (no Tailscale SDK required). When active, Argus advertises via Bonjour (`_argus._tcp`) and includes any detected Tailscale `100.64.0.0/10` IP in the QR code.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let error = runtime.hostError {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(18)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))

                if runtime.isHostModeEnabled, let payload = runtime.pairingPayload {
                    HStack(alignment: .top, spacing: 24) {
                        VStack(spacing: 10) {
                            if let json = runtime.pairingJSON, let qr = QRCodeRenderer.image(from: json) {
                                Image(nsImage: qr)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 220, height: 220)
                                    .padding(12)
                                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                            }
                            Text("Scan with Argus iOS Companion")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(
                                    runtime.connectedViewers > 0 ? "\(runtime.connectedViewers) viewer(s) connected" : "Waiting for viewer…",
                                    systemImage: runtime.connectedViewers > 0 ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right"
                                )
                                .font(.headline)
                                .foregroundStyle(runtime.connectedViewers > 0 ? .green : .primary)
                                Spacer()
                                Button("Refresh IPs") {
                                    runtime.refreshPairingAddresses()
                                }
                                .controlSize(.small)
                            }

                            LabeledContent("Port", value: "\(payload.port)")
                                .font(.callout.monospacedDigit())
                            LabeledContent("Permission", value: payload.perm == .rw ? "Read / Write (Stop allowed)" : "Read-Only")
                                .font(.callout)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Candidate Hosts")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(payload.hosts, id: \.self) { host in
                                    HStack(spacing: 6) {
                                        Text(host)
                                            .font(.callout.monospaced())
                                        Text(NetworkAddressDetector.isTailscaleIPv4(host) ? "Tailscale" : "LAN")
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                (NetworkAddressDetector.isTailscaleIPv4(host) ? Color.purple : Color.blue).opacity(0.16),
                                                in: Capsule()
                                            )
                                    }
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text("TLS Fingerprint (SHA-256)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(payload.fp)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .lineLimit(2)
                            }

                            Button {
                                if let json = runtime.pairingJSON {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(json, forType: .string)
                                    copiedJSON = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(2))
                                        copiedJSON = false
                                    }
                                }
                            } label: {
                                Label(copiedJSON ? "Copied Pairing JSON" : "Copy Pairing JSON", systemImage: copiedJSON ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 4)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(18)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(24)
        }
        .navigationTitle("Remote / Host Mode")
    }
}

private struct SummaryTile: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(title, systemImage: symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            Text(value)
                .font(.title2.monospacedDigit().weight(.semibold))
                .foregroundStyle(tint == .secondary ? .primary : tint)
                .lineLimit(1)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct ChartCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
            content
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}

private enum QRCodeRenderer {
    static func image(from string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}
