import AppKit
import ArgusCore
import Charts
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The 1200×800 main dashboard window styled for macOS Tahoe (Liquid Glass chrome,
/// clean content cards) with live + SQLite history charts, Homebrew updates,
/// CSV/JSON export, Tier 1 Host Mode QR pairing, and Settings.
struct DashboardView: View {
    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case hardware = "Hardware"
        case benchmarks = "Benchmarks"
        case ports = "Ports"
        case updates = "Updates"
        case fleet = "Fleet"
        case remote = "Remote / Host"
        case settings = "Settings"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .overview: "chart.xyaxis.line"
            case .hardware: "cpu"
            case .benchmarks: "chart.bar.xaxis"
            case .ports: "network.badge.shield.half.filled"
            case .updates: "arrow.triangle.2.circlepath"
            case .fleet: "server.rack"
            case .remote: "iphone.radiowaves.left.and.right"
            case .settings: "gearshape"
            }
        }
    }

    @Bindable var runtime: AppRuntime
    @State private var selection: Section = .overview
    @State private var portQuery: String = ""
    @State private var copiedJSON: Bool = false
    @State private var copiedUpgradeCmd: Bool = false

    var body: some View {
        NavigationSplitView {
            List(Section.allCases, selection: $selection) { section in
                HStack {
                    Label(section.rawValue, systemImage: section.symbol)
                    if section == .updates && !runtime.outdatedPackages.isEmpty {
                        Spacer()
                        Text("\(runtime.outdatedPackages.count)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.22), in: Capsule())
                    }
                }
                .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .navigationTitle("Argus")
        } detail: {
            ZStack {
                ArgusMacAmbientBackground()

                Group {
                    switch selection {
                    case .overview:
                        overviewContent
                    case .hardware:
                        hardwareContent
                    case .benchmarks:
                        BenchmarksView(runtime: runtime)
                    case .ports:
                        portsContent
                    case .updates:
                        updatesContent
                    case .fleet:
                        FleetDashboardView()
                    case .remote:
                        remoteContent
                    case .settings:
                        SettingsContentView(runtime: runtime)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button("Export Raw CSV (1h)") {
                        runtime.exportMetrics(tier: .raw, format: .csv, window: .oneHour)
                    }
                    Button("Export Raw JSON (1h)") {
                        runtime.exportMetrics(tier: .raw, format: .json, window: .oneHour)
                    }
                    Divider()
                    Button("Export 24h CSV") {
                        runtime.exportMetrics(tier: .oneMinute, format: .csv, window: .twentyFourHours)
                    }
                    Button("Export 24h JSON (export-v1)") {
                        runtime.exportMetrics(tier: .oneMinute, format: .json, window: .twentyFourHours)
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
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

    // MARK: - Overview

    private var overviewContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    ArgusGlassContainer(spacing: 6) {
                        HStack(spacing: 4) {
                            ForEach(AppRuntime.RangeOption.allCases) { option in
                                Button(option.rawValue) {
                                    runtime.selectRange(option)
                                }
                                .buttonStyle(.plain)
                                .font(.caption.weight(runtime.selectedRange == option ? .semibold : .medium))
                                .padding(.horizontal, 11)
                                .padding(.vertical, 6)
                                .argusGlassSurface(
                                    in: Capsule(),
                                    tint: runtime.selectedRange == option ? ArgusPalette.cpu : nil,
                                    interactive: true
                                )
                            }
                        }
                    }

                    Spacer()

                    if runtime.isHostModeEnabled {
                        Label(
                            runtime.connectedViewers > 0 ? "\(runtime.connectedViewers) viewer live" : "Host ready",
                            systemImage: "dot.radiowaves.left.and.right"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .argusGlassSurface(in: Capsule(), tint: .green)
                    }
                }

                if let msg = runtime.lastActionMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: 14) {
                    SummaryTile(
                        title: "CPU Usage",
                        value: runtime.latestSnapshot.map { String(format: "%.1f%%", $0.cpu.usagePercent) } ?? "—",
                        detail: "System total",
                        symbol: "cpu",
                        tint: ArgusPalette.cpu
                    )
                    SummaryTile(
                        title: "Memory",
                        value: runtime.latestSnapshot.map { TelemetryFormat.gigabytes($0.memory.usedBytes) } ?? "—",
                        detail: runtime.latestSnapshot.map {
                            "of \(TelemetryFormat.gigabytes($0.memory.totalBytes)) · \($0.memory.pressure.rawValue)"
                        } ?? "Waiting for sample",
                        symbol: "memorychip",
                        tint: ArgusPalette.memoryPressure(runtime.latestSnapshot?.memory.pressure)
                    )
                    SummaryTile(
                        title: "Network",
                        value: runtime.latestSnapshot.map { "↓ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondIn))" } ?? "—",
                        detail: runtime.latestSnapshot.map { "↑ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondOut))" } ?? "—",
                        symbol: "arrow.up.arrow.down",
                        tint: ArgusPalette.netDownload
                    )
                    SummaryTile(
                        title: "Listening Ports",
                        value: "\(runtime.ports.count)",
                        detail: runtime.isHostModeEnabled ? "Host Mode active" : "Host Mode off",
                        symbol: "dot.radiowaves.left.and.right",
                        tint: runtime.isHostModeEnabled ? .green : .secondary
                    )
                }

                if runtime.selectedRange == .live {
                    liveCharts
                } else {
                    historicalCharts
                }
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Overview")
    }

    @ViewBuilder
    private var liveCharts: some View {
        let series = Array(runtime.history.suffix(120))
        ChartCard(title: "CPU & Memory Utilization (%) — Live") {
            Chart {
                ForEach(Array(series.enumerated()), id: \.offset) { idx, snap in
                    LineMark(
                        x: .value("Time", idx),
                        y: .value("CPU %", snap.cpu.usagePercent),
                        series: .value("Metric", "CPU")
                    )
                    .foregroundStyle(ArgusPalette.cpu)
                    .lineStyle(StrokeStyle(lineWidth: 2))

                    LineMark(
                        x: .value("Time", idx),
                        y: .value("Memory %", TelemetryFormat.memoryPercent(snap.memory)),
                        series: .value("Metric", "Memory")
                    )
                    .foregroundStyle(ArgusPalette.memoryWarning)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                }
            }
            .chartYScale(domain: 0...100)
            .chartXAxis(.hidden)
            .chartLegend(position: .top)
            .frame(height: 220)
        }

        ChartCard(title: "Network Throughput (bytes/sec) — Live") {
            Chart {
                ForEach(Array(series.enumerated()), id: \.offset) { idx, snap in
                    AreaMark(
                        x: .value("Time", idx),
                        y: .value("Download", snap.network.bytesPerSecondIn),
                        series: .value("Direction", "Download")
                    )
                    .foregroundStyle(ArgusPalette.netDownload.opacity(0.18))
                    LineMark(
                        x: .value("Time", idx),
                        y: .value("Download", snap.network.bytesPerSecondIn),
                        series: .value("Direction", "Download")
                    )
                    .foregroundStyle(ArgusPalette.netDownload)

                    LineMark(
                        x: .value("Time", idx),
                        y: .value("Upload", snap.network.bytesPerSecondOut),
                        series: .value("Direction", "Upload")
                    )
                    .foregroundStyle(ArgusPalette.netUpload)
                }
            }
            .chartXAxis(.hidden)
            .chartLegend(position: .top)
            .frame(height: 180)
        }
    }

    @ViewBuilder
    private var historicalCharts: some View {
        if runtime.historyPoints.isEmpty {
            ArgusContentCard(padding: 36) {
                ContentUnavailableView(
                    "Collecting History",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("No stored SQLite samples for \(runtime.selectedRange.rawValue) yet. Samples flush automatically every 10 seconds.")
                )
            }
        } else {
            if let trend = runtime.trendSummary {
                ArgusContentCard(padding: 14) {
                    HStack(spacing: 18) {
                        Label("Trend (\(trend.windowLabel))", systemImage: "chart.line.uptrend.xyaxis")
                            .font(.subheadline.weight(.semibold))
                        Text("CPU Avg \(String(format: "%.1f%%", trend.cpuAvg))")
                            .font(.caption.monospacedDigit())
                        Text("Peak \(String(format: "%.1f%%", trend.cpuMax))")
                            .font(.caption.monospacedDigit())
                        Text(String(format: "Slope %+.2f%%/hr", trend.cpuSlopePerHour))
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(trend.cpuSlopePerHour > 0.5 ? .orange : (trend.cpuSlopePerHour < -0.5 ? .green : .secondary))
                        Spacer()
                        Text("Peak RAM \(TelemetryFormat.gigabytes(trend.memoryPeakBytes))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ChartCard(title: "CPU & Memory Utilization (%) — \(runtime.selectedRange.rawValue)") {
                Chart(runtime.historyPoints) { point in
                    let memPct = point.memoryTotalBytes > 0
                        ? Double(point.memoryUsedAvg) / Double(point.memoryTotalBytes) * 100.0
                        : 0
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("CPU Avg %", point.cpuAvg),
                        series: .value("Metric", "CPU Avg")
                    )
                    .foregroundStyle(ArgusPalette.cpu)
                    .lineStyle(StrokeStyle(lineWidth: 2))

                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("CPU Max %", point.cpuMax),
                        series: .value("Metric", "CPU Max")
                    )
                    .foregroundStyle(ArgusPalette.cpu.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))

                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Memory Avg %", memPct),
                        series: .value("Metric", "Memory Avg")
                    )
                    .foregroundStyle(ArgusPalette.memoryWarning)
                    .lineStyle(StrokeStyle(lineWidth: 2))
                }
                .chartYScale(domain: 0...100)
                .chartLegend(position: .top)
                .frame(height: 220)
            }

            ChartCard(title: "Network Throughput (bytes/sec) — \(runtime.selectedRange.rawValue)") {
                Chart(runtime.historyPoints) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Download", point.netInAvg),
                        series: .value("Direction", "Download")
                    )
                    .foregroundStyle(ArgusPalette.netDownload)

                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Upload", point.netOutAvg),
                        series: .value("Direction", "Upload")
                    )
                    .foregroundStyle(ArgusPalette.netUpload)
                }
                .chartLegend(position: .top)
                .frame(height: 180)
            }
        }
    }

    // MARK: - Hardware

    private var hardwareContent: some View {
        ScrollView {
            let snap = runtime.latestSnapshot
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 14)], spacing: 14) {
                SummaryTile(
                    title: "CPU",
                    value: snap.map { String(format: "%.1f%%", $0.cpu.usagePercent) } ?? "—",
                    detail: "Mach HOST_CPU_LOAD_INFO",
                    symbol: "cpu",
                    tint: ArgusPalette.cpu
                )
                SummaryTile(
                    title: "Memory",
                    value: snap.map { "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) / \(TelemetryFormat.gigabytes($0.memory.totalBytes))" } ?? "—",
                    detail: "Pressure: \(snap?.memory.pressure.rawValue ?? "—")",
                    symbol: "memorychip",
                    tint: ArgusPalette.memoryPressure(snap?.memory.pressure)
                )
                SummaryTile(
                    title: "GPU",
                    value: snap?.gpu.map { String(format: "%.1f%%", $0.usagePercent) } ?? "Unavailable",
                    detail: "User-space IOAccelerator",
                    symbol: "display",
                    tint: ArgusPalette.gpu
                )
                SummaryTile(
                    title: "NPU (ANE)",
                    value: snap?.npu.map { String(format: "%.1f%%", $0.usagePercent) } ?? "Unavailable",
                    detail: "Planned via helper/IOReport",
                    symbol: "brain",
                    tint: ArgusPalette.npu
                )
                SummaryTile(
                    title: "Thermal",
                    value: snap?.thermal.map { String(format: "%.1f °C", $0.celsius) } ?? "Unavailable",
                    detail: snap?.thermal?.sensor ?? "IOHIDEventSystem",
                    symbol: "thermometer.medium",
                    tint: ArgusPalette.thermal
                )
                SummaryTile(
                    title: "Display Brightness",
                    value: snap?.brightness.map { String(format: "%.0f%%", $0.level * 100) } ?? "Unavailable",
                    detail: "Primary display",
                    symbol: "sun.max",
                    tint: ArgusPalette.brightness
                )
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Hardware")
    }

    // MARK: - Ports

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
            .scrollContentBackground(.hidden)
            .searchable(text: $portQuery, prompt: "Filter by port, process, or project")
        }
        .navigationTitle("Ports")
    }

    // MARK: - Updates (Homebrew)

    private var updatesContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Homebrew Outdated Packages")
                            .font(.headline)
                        if let checked = runtime.lastUpdatesCheck {
                            Text("Last checked \(checked.formatted(date: .omitted, time: .shortened))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Runs `brew outdated --json=v2` locally with auto-update disabled.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    ArgusGlassContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            if !runtime.outdatedPackages.isEmpty {
                                Button {
                                    let names = runtime.outdatedPackages.map(\.name).joined(separator: " ")
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString("brew upgrade \(names)", forType: .string)
                                    copiedUpgradeCmd = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(2))
                                        copiedUpgradeCmd = false
                                    }
                                } label: {
                                    Label(copiedUpgradeCmd ? "Copied" : "Copy Upgrade Cmd", systemImage: copiedUpgradeCmd ? "checkmark" : "doc.on.doc")
                                }
                                .argusGlassButtonStyle(prominent: false)
                            }

                            Button {
                                runtime.refreshOutdatedPackages()
                            } label: {
                                if runtime.isCheckingUpdates {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("Check Updates", systemImage: "arrow.clockwise")
                                }
                            }
                            .argusGlassButtonStyle(prominent: true)
                            .disabled(runtime.isCheckingUpdates)
                        }
                    }
                }

                if let error = runtime.updatesError {
                    ArgusContentCard {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    }
                }

                if runtime.outdatedPackages.isEmpty && !runtime.isCheckingUpdates {
                    ArgusContentCard(padding: 36) {
                        ContentUnavailableView(
                            runtime.lastUpdatesCheck == nil ? "Not Checked Yet" : "All Up to Date",
                            systemImage: runtime.lastUpdatesCheck == nil ? "shippingbox" : "checkmark.circle",
                            description: Text(
                                runtime.lastUpdatesCheck == nil
                                    ? "Click Check Updates to scan your local Homebrew installation."
                                    : "No outdated formulae or casks found."
                            )
                        )
                    }
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(runtime.outdatedPackages) { pkg in
                            ArgusContentCard(padding: 12) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(pkg.name)
                                                .font(.body.weight(.semibold))
                                            Text(pkg.isCask ? "CASK" : "FORMULA")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background((pkg.isCask ? Color.purple : Color.blue).opacity(0.16), in: Capsule())
                                        }
                                        Text("\(pkg.installedVersion)  →  \(pkg.currentVersion)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Updates")
    }

    // MARK: - Remote / Host Mode

    private var remoteContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ArgusContentCard(padding: 18) {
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

                        Text("Tailscale / WireGuard works transparently over the same TLS WebSocket (no Tailscale SDK required). Bearer tokens persist across restarts until you rotate them.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if let error = runtime.hostError {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }

                if runtime.isHostModeEnabled, let payload = runtime.pairingPayload {
                    ArgusContentCard(padding: 18) {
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
                                        let isTS = NetworkAddressDetector.isTailscaleIPv4(host)
                                        HStack(spacing: 6) {
                                            Text(host)
                                                .font(.callout.monospaced())
                                            Text(isTS ? "Tailscale" : "LAN")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background((isTS ? ArgusPalette.routeTailscale : ArgusPalette.routeLAN).opacity(0.16), in: Capsule())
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

                                ArgusGlassContainer(spacing: 8) {
                                    HStack(spacing: 8) {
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
                                        .argusGlassButtonStyle(prominent: true)

                                        Button("Rotate Token", role: .destructive) {
                                            runtime.rotatePairingToken()
                                        }
                                        .argusGlassButtonStyle(prominent: false)
                                    }
                                }
                                .padding(.top, 4)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Remote / Host Mode")
    }
}

/// Shared settings content used by both the Dashboard "Settings" section and the macOS `Settings` scene (`⌘,`).
struct SettingsContentView: View {
    @Bindable var runtime: AppRuntime
    @State private var licenseKeyInput: String = ""
    @State private var analyticsEndpointInput: String = ""
    @State private var signalingEndpointInput: String = ""
    @State private var proRelayEndpointInput: String = ""
    @State private var loadedEndpoints: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("General")
                            .font(.headline)
                        Toggle("Launch Argus at Login", isOn: Binding(
                            get: { runtime.launchAtLoginEnabled },
                            set: { runtime.setLaunchAtLogin($0) }
                        ))
                        Text("Starts Argus quietly in the menu bar when you sign in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("License & Tier")
                                .font(.headline)
                            Spacer()
                            Text(runtime.effectiveLicenseState.tier == .pro ? "PRO" : "FREE")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    (runtime.effectiveLicenseState.tier == .pro ? Color.green : Color.secondary).opacity(0.18),
                                    in: Capsule()
                                )
                        }

                        switch runtime.effectiveLicenseState {
                        case .free:
                            HStack(spacing: 8) {
                                SecureField("Lemon Squeezy License Key", text: $licenseKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                Button(runtime.isActivatingLicense ? "Checking…" : "Activate") {
                                    runtime.activateLicense(key: licenseKeyInput)
                                }
                                .argusGlassButtonStyle(prominent: true)
                                .disabled(runtime.isActivatingLicense || licenseKeyInput.trimmingCharacters(in: .whitespaces).isEmpty)
                            }
                            Text("Free includes local monitoring, dev toolkit, CSV/JSON export, and LAN/Tailscale Fleet View.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case let .pro(maskedKey, _, graceUntil):
                            LabeledContent("Active Key", value: maskedKey)
                                .font(.callout.monospaced())
                            LabeledContent("Offline Grace Until", value: graceUntil.formatted(date: .abbreviated, time: .omitted))
                                .font(.callout)
                            Button("Deactivate License", role: .destructive) {
                                runtime.clearLicense()
                            }
                            .controlSize(.small)
                        case let .graceExpired(maskedKey):
                            Text("Offline grace expired for \(maskedKey). Reconnect and reactivate to continue Pro features.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            HStack(spacing: 8) {
                                SecureField("License Key", text: $licenseKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                Button("Revalidate") {
                                    runtime.activateLicense(key: licenseKeyInput)
                                }
                                .argusGlassButtonStyle(prominent: true)
                            }
                        }

                        if let msg = runtime.licenseMessage {
                            Text(msg)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Alerts")
                            .font(.headline)
                        ForEach(runtime.alertRules) { rule in
                            Toggle(isOn: Binding(
                                get: { rule.isEnabled },
                                set: { runtime.setAlertRuleEnabled(id: rule.id, enabled: $0) }
                            )) {
                                HStack {
                                    Text(rule.name)
                                    Text(rule.severity.rawValue.uppercased())
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(rule.severity == .critical ? .red : .orange)
                                }
                            }
                        }

                        if !runtime.recentAlerts.isEmpty {
                            Divider()
                            Text("Recent Alerts")
                                .font(.subheadline.weight(.semibold))
                            ForEach(runtime.recentAlerts.prefix(5)) { event in
                                HStack {
                                    Circle()
                                        .fill(event.severity == .critical ? .red : .orange)
                                        .frame(width: 6, height: 6)
                                    Text("\(event.title): \(event.message)")
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(event.timestamp.formatted(date: .omitted, time: .shortened))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Cloud & Remote Endpoints (Optional)")
                            .font(.headline)
                        TextField("Analytics Ping URL (https://…)", text: $analyticsEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        TextField("Tier 2 Signaling URL (wss://…)", text: $signalingEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        TextField("Tier 3 Pro Relay URL (wss://…)", text: $proRelayEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: 10) {
                            Button("Save Endpoints") {
                                runtime.saveRemoteEndpoints(
                                    analytics: analyticsEndpointInput,
                                    signaling: signalingEndpointInput,
                                    relay: proRelayEndpointInput
                                )
                            }
                            .argusGlassButtonStyle(prominent: false)
                            if let msg = runtime.endpointsMessage {
                                Text(msg)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text("Leave blank to stay completely offline/LAN-only. Only HTTPS/WSS URLs are allowed (HTTP/WS allowed on localhost for development).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onAppear {
                    guard !loadedEndpoints else { return }
                    loadedEndpoints = true
                    analyticsEndpointInput = runtime.remoteEndpoints.analyticsPingURL?.absoluteString ?? ""
                    signalingEndpointInput = runtime.remoteEndpoints.signalingBaseURL?.absoluteString ?? ""
                    proRelayEndpointInput = runtime.remoteEndpoints.proRelayBaseURL?.absoluteString ?? ""
                }

                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Privacy")
                            .font(.headline)
                        Toggle("Disable Anonymous Active-Device Ping", isOn: Binding(
                            get: { runtime.analyticsOptOut },
                            set: { runtime.setAnalyticsOptOut($0) }
                        ))
                        Text("When enabled (default), Argus sends at most once every 24h only `{ \"install_id\": \"<uuid-v4>\", \"platform\": \"macos\" }` — no hardware, IP, or telemetry data ever leaves your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ArgusContentCard(padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Local SQLite Database")
                                .font(.headline)
                            Spacer()
                            Button("Run Rollup & Prune") {
                                Task { await runtime.runMaintenanceNow() }
                            }
                            .argusGlassButtonStyle(prominent: false)
                            .controlSize(.small)
                        }

                        if let stats = runtime.storeStats {
                            LabeledContent("Raw samples (24h)", value: "\(stats.rawCount)")
                                .font(.callout.monospacedDigit())
                            LabeledContent("1m rollups (30d)", value: "\(stats.rollup1mCount)")
                                .font(.callout.monospacedDigit())
                            LabeledContent("15m rollups (30d)", value: "\(stats.rollup15mCount)")
                                .font(.callout.monospacedDigit())
                            if let path = stats.databasePath {
                                Text(path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        } else {
                            Text(runtime.storeError ?? "Initializing local SQLite store…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(24)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Settings")
    }
}

private struct SummaryTile: View {
    let title: String
    let value: String
    let detail: String
    let symbol: String
    let tint: Color

    var body: some View {
        ArgusContentCard(padding: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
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
        }
    }
}

private struct ChartCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        ArgusContentCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                Text(title)
                    .font(.headline)
                content
            }
        }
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
