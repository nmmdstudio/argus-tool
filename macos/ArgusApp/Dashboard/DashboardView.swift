import AppKit
import ArgusCore
import Charts
import CoreImage.CIFilterBuiltins
import SwiftUI

/// The 1200×800 main dashboard (SYSTEM.md §3.1): grouped native sidebar,
/// status line, six metrics, needs-attention, hairline tables, LineMark-only
/// charts, Homebrew updates, export-v1 CSV/JSON export, Tier 1 Host Mode
/// pairing, alerts, settings, and the ⌘K command palette.
struct DashboardView: View {
    enum SidebarSection: String, CaseIterable, Identifiable {
        case overview = "Overview"
        case hardware = "Hardware"
        case ports = "Ports"
        case containersVMs = "Containers & VMs"
        case storage = "Storage"
        case workstation = "Workstation"
        case benchmarks = "Benchmarks"
        case updates = "Updates"
        case localAI = "Local AI"
        case usage = "Usage"
        case devices = "Devices"
        case tailscale = "Tailscale"
        case remote = "Remote / Host"
        case alerts = "Alerts"
        case weekly = "Weekly"
        case settings = "Settings"

        var id: String { rawValue }

        var group: String {
            switch self {
            case .overview, .hardware, .ports, .containersVMs, .storage, .workstation, .benchmarks, .updates: "Machine"
            case .localAI, .usage: "AI"
            case .devices, .tailscale, .remote: "Fleet"
            case .alerts, .weekly, .settings: "Me"
            }
        }

        var symbol: String {
            switch self {
            case .overview: "chart.xyaxis.line"
            case .hardware: "cpu"
            case .ports: "network"
            case .containersVMs: "shippingbox"
            case .storage: "internaldrive"
            case .workstation: "wrench.and.screwdriver"
            case .benchmarks: "chart.bar.xaxis"
            case .updates: "arrow.triangle.2.circlepath"
            case .localAI: "brain"
            case .usage: "dollarsign.circle"
            case .devices: "server.rack"
            case .tailscale: "point.3.connected.trianglepath.dotted"
            case .remote: "antenna.radiowaves.left.and.right"
            case .alerts: "bell"
            case .weekly: "calendar.badge.clock"
            case .settings: "gearshape"
            }
        }
    }

    @Bindable var runtime: AppRuntime
    @State private var selection: SidebarSection = .overview
    @State private var portQuery: String = ""
    @State private var copiedJSON: Bool = false
    @State private var copiedUpgradeCmd: Bool = false

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 184, ideal: 200)
                .navigationTitle("Argus")
        } detail: {
            detailContent
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu {
                    Button("Export Raw CSV (1 h)") {
                        runtime.exportMetrics(tier: .raw, format: .csv, window: .oneHour)
                    }
                    Button("Export Raw JSON (1 h)") {
                        runtime.exportMetrics(tier: .raw, format: .json, window: .oneHour)
                    }
                    Divider()
                    Button("Export 24 h CSV") {
                        runtime.exportMetrics(tier: .oneMinute, format: .csv, window: .twentyFourHours)
                    }
                    Button("Export 24 h JSON (export-v1)") {
                        runtime.exportMetrics(tier: .oneMinute, format: .json, window: .twentyFourHours)
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
            }
        }
        .sheet(isPresented: $runtime.isCommandPalettePresented) {
            CommandPaletteView(runtime: runtime) { section in
                selection = section
            }
        }
    }

    // MARK: - Sidebar (grouped, native List)

    private var sidebar: some View {
        List(selection: $selection) {
            ForEach(groupedSections, id: \.name) { group in
                Section {
                    ForEach(group.sections) { section in
                        HStack(spacing: ArgusTheme.Space.sm) {
                            Label(section.rawValue, systemImage: section.symbol)
                            if section == .updates, !runtime.outdatedPackages.isEmpty {
                                Spacer()
                                Text("\(runtime.outdatedPackages.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tag(section)
                    }
                } header: {
                    Text(group.name)
                }
            }
        }
    }

    private struct SidebarGroup {
        let name: String
        let sections: [SidebarSection]
    }

    private var groupedSections: [SidebarGroup] {
        var order: [String] = []
        var groups: [String: [SidebarSection]] = [:]
        for section in SidebarSection.allCases {
            if groups[section.group] == nil {
                order.append(section.group)
                groups[section.group] = []
            }
            groups[section.group]?.append(section)
        }
        return order.compactMap { name in
            groups[name].map { SidebarGroup(name: name, sections: $0) }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detailContent: some View {
        switch selection {
        case .overview: overviewContent
        case .hardware: hardwareContent
        case .ports: portsContent
        case .containersVMs: ContainersVMsView(runtime: runtime)
        case .storage: StorageView(runtime: runtime)
        case .workstation: WorkstationView(runtime: runtime)
        case .benchmarks: BenchmarksView(runtime: runtime)
        case .updates: updatesContent
        case .localAI: LocalAIView(runtime: runtime)
        case .usage: UsageView(runtime: runtime)
        case .devices: FleetDashboardView()
        case .tailscale: TailnetView(runtime: runtime)
        case .remote: remoteContent
        case .alerts: alertsContent
        case .weekly: WeeklyDigestView(runtime: runtime)
        case .settings: SettingsContentView(runtime: runtime)
        }
    }

    // MARK: Overview

    private var overviewContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                statusLine

                HStack(spacing: ArgusTheme.Space.md) {
                    Picker(
                        "Range",
                        selection: Binding(
                            get: { runtime.selectedRange },
                            set: { runtime.selectRange($0) }
                        )
                    ) {
                        ForEach(AppRuntime.RangeOption.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 300)

                    Spacer()

                    if runtime.isHostModeEnabled {
                        HStack(spacing: ArgusTheme.Space.xs) {
                            Rectangle()
                                .fill(ArgusTheme.ok)
                                .frame(width: 6, height: 6)
                            Text(
                                runtime.connectedViewers > 0
                                    ? "Host · \(runtime.connectedViewers) viewer"
                                    : "Host ready"
                            )
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                }

                if let message = runtime.lastActionMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                metricsPanel

                needsAttentionPanel

                if runtime.selectedRange == .live {
                    liveCharts
                } else {
                    historicalCharts
                }

                listeningPreview
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Overview")
    }

    /// SYSTEM.md §3.1: host name · route · uptime · last sample time.
    private var statusLine: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            Text(runtime.hostName)
                .font(.callout.weight(.medium))
            if runtime.isHostModeEnabled {
                ArgusNeutralTag(text: "LAN")
            } else {
                Text("Host off")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Text(TelemetryFormat.uptime(from: runtime.startedAt))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            if let snapshot = runtime.latestSnapshot {
                Text("Sample \(TelemetryFormat.relativeTime(from: snapshot.timestamp))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
    }

    private var metricsPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "CPU",
                    value: runtime.latestSnapshot.map { String(format: "%.1f", $0.cpu.usagePercent) } ?? "—",
                    unit: "%",
                    hue: ArgusTheme.cpu,
                    series: runtime.history.suffix(60).map(\.cpu.usagePercent)
                )
                ArgusMetric(
                    label: "Memory",
                    value: runtime.latestSnapshot.map { String(format: "%.0f", TelemetryFormat.memoryPercent($0.memory)) } ?? "—",
                    unit: "%",
                    detail: runtime.latestSnapshot.map {
                        "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) of \(TelemetryFormat.gigabytes($0.memory.totalBytes))"
                    },
                    hue: ArgusTheme.memory,
                    series: runtime.history.suffix(60).map { TelemetryFormat.memoryPercent($0.memory) }
                )
                ArgusMetric(
                    label: "GPU",
                    value: runtime.latestSnapshot?.gpu.map { String(format: "%.1f", $0.usagePercent) } ?? "—",
                    unit: "%",
                    hue: ArgusTheme.gpu,
                    series: runtime.history.suffix(60).compactMap(\.gpu?.usagePercent)
                )
                ArgusMetric(
                    label: "Network",
                    value: runtime.latestSnapshot.map { String(format: "%.1f", Double($0.network.bytesPerSecondIn) / 1_048_576) } ?? "—",
                    unit: "MB/s",
                    detail: runtime.latestSnapshot.map { "↑ \(TelemetryFormat.bytesPerSecond($0.network.bytesPerSecondOut))" },
                    hue: ArgusTheme.network,
                    series: runtime.history.suffix(60).map { Double($0.network.bytesPerSecondIn) }
                )
                ArgusMetric(
                    label: "Temp",
                    value: runtime.latestSnapshot?.thermal.map { String(format: "%.1f", $0.celsius) } ?? "—",
                    unit: "°C",
                    detail: runtime.latestSnapshot?.thermal?.sensor,
                    hue: ArgusTheme.temperature,
                    series: runtime.history.suffix(60).compactMap(\.thermal?.celsius)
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

    private var needsAttentionPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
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
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Charts (LineMark only; solid vs dashed, no area fills)

    @ViewBuilder
    private var liveCharts: some View {
        let series = Array(runtime.history.suffix(120))
        ChartPanel(title: "CPU & Memory (%) — Live") {
            ChartPanelLegend(entries: [
                ("CPU", .primary, false),
                ("Memory", .secondary, true),
            ])
            Chart {
                ForEach(Array(series.enumerated()), id: \.offset) { index, snapshot in
                    LineMark(
                        x: .value("Time", index),
                        y: .value("CPU %", snapshot.cpu.usagePercent),
                        series: .value("Metric", "CPU")
                    )
                    .foregroundStyle(.primary)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))

                    LineMark(
                        x: .value("Time", index),
                        y: .value("Memory %", TelemetryFormat.memoryPercent(snapshot.memory)),
                        series: .value("Metric", "Memory")
                    )
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
            .chartYScale(domain: 0...100)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(values: [0.0, 50.0, 100.0])
            }
            .frame(height: 200)
        }

        ChartPanel(title: "Network Throughput — Live") {
            ChartPanelLegend(entries: [
                ("Download", ArgusTheme.network, false),
                ("Upload", ArgusTheme.network, true),
            ])
            Chart {
                ForEach(Array(series.enumerated()), id: \.offset) { index, snapshot in
                    LineMark(
                        x: .value("Time", index),
                        y: .value("Download", snapshot.network.bytesPerSecondIn),
                        series: .value("Direction", "Download")
                    )
                    .foregroundStyle(ArgusTheme.network)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))

                    LineMark(
                        x: .value("Time", index),
                        y: .value("Upload", snapshot.network.bytesPerSecondOut),
                        series: .value("Direction", "Upload")
                    )
                    .foregroundStyle(ArgusTheme.network)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
            }
            .frame(height: 160)
        }
    }

    @ViewBuilder
    private var historicalCharts: some View {
        if runtime.historyPoints.isEmpty {
            ArgusPanel(padding: ArgusTheme.Space.xxl) {
                ContentUnavailableView(
                    "Collecting History",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("No stored SQLite samples for \(runtime.selectedRange.rawValue) yet. Samples flush automatically every 10 seconds.")
                )
            }
        } else {
            if let trend = runtime.trendSummary {
                ArgusPanel(padding: runtime.dataDensity.panelPadding) {
                    HStack(spacing: ArgusTheme.Space.lg) {
                        Text("Trend (\(trend.windowLabel))")
                            .font(.subheadline.weight(.semibold))
                        Text("CPU avg \(String(format: "%.1f%%", trend.cpuAvg))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("Peak \(String(format: "%.1f%%", trend.cpuMax))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text(String(format: "Slope %+.2f%%/hr", trend.cpuSlopePerHour))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(trend.cpuSlopePerHour > 0.5 ? ArgusTheme.warn : (trend.cpuSlopePerHour < -0.5 ? ArgusTheme.ok : .secondary))
                        Spacer()
                        Text("Peak RAM \(TelemetryFormat.gigabytes(trend.memoryPeakBytes))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ChartPanel(title: "CPU & Memory (%) — \(runtime.selectedRange.rawValue)") {
                ChartPanelLegend(entries: [
                    ("CPU avg", .primary, false),
                    ("Memory avg", .secondary, true),
                ])
                Chart(runtime.historyPoints) { point in
                    let memPct = point.memoryTotalBytes > 0
                        ? Double(point.memoryUsedAvg) / Double(point.memoryTotalBytes) * 100.0
                        : 0
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("CPU Avg %", point.cpuAvg),
                        series: .value("Metric", "CPU avg")
                    )
                    .foregroundStyle(.primary)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))

                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Memory Avg %", memPct),
                        series: .value("Metric", "Memory avg")
                    )
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(values: [0.0, 50.0, 100.0])
                }
                .frame(height: 200)
            }

            ChartPanel(title: "Network Throughput — \(runtime.selectedRange.rawValue)") {
                ChartPanelLegend(entries: [
                    ("Download", ArgusTheme.network, false),
                    ("Upload", ArgusTheme.network, true),
                ])
                Chart(runtime.historyPoints) { point in
                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Download", point.netInAvg),
                        series: .value("Direction", "Download")
                    )
                    .foregroundStyle(ArgusTheme.network)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))

                    LineMark(
                        x: .value("Time", point.timestamp),
                        y: .value("Upload", point.netOutAvg),
                        series: .value("Direction", "Upload")
                    )
                    .foregroundStyle(ArgusTheme.network)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3))
                }
                .frame(height: 160)
            }
        }
    }

    private var listeningPreview: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Listening Ports")
                        .font(.subheadline.weight(.semibold))
                    Text("\(min(runtime.ports.count, 4)) of \(runtime.ports.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Show All") {
                        selection = .ports
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.xs)

                if runtime.ports.isEmpty {
                    Text("No listening sockets detected.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                } else {
                    ForEach(Array(runtime.ports.prefix(4).enumerated()), id: \.element.id) { index, entry in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            Text(verbatim: ":\(entry.port)")
                                .font(.callout.monospaced().weight(.medium))
                                .frame(width: 64, alignment: .leading)
                            Text(entry.project ?? entry.processName)
                                .font(.caption.weight(.medium))
                            Text(entry.processName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            ArgusNeutralTag(text: entry.transport == .tcp ? "TCP" : "UDP")
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                    }
                }
            }
        }
    }

    // MARK: Hardware

    private var hardwareContent: some View {
        ScrollView {
            let snap = runtime.latestSnapshot
            let recent = Array(runtime.history.suffix(60))
            ArgusPanel(padding: runtime.dataDensity.panelPadding) {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 220), spacing: ArgusTheme.Space.md)],
                    spacing: ArgusTheme.Space.md
                ) {
                    ArgusMetric(
                        label: "CPU",
                        value: snap.map { String(format: "%.1f", $0.cpu.usagePercent) } ?? "—",
                        unit: "%",
                        detail: "Mach host statistics",
                        hue: ArgusTheme.cpu,
                        series: recent.map(\.cpu.usagePercent)
                    )
                    ArgusMetric(
                        label: "Memory",
                        value: snap.map { "\(TelemetryFormat.gigabytes($0.memory.usedBytes)) of \(TelemetryFormat.gigabytes($0.memory.totalBytes))" } ?? "—",
                        detail: "Pressure: \(snap?.memory.pressure.rawValue ?? "—")",
                        hue: ArgusTheme.memory,
                        series: recent.map { TelemetryFormat.memoryPercent($0.memory) },
                        valueState: memoryState(snap?.memory.pressure)
                    )
                    ArgusMetric(
                        label: "GPU",
                        value: snap?.gpu.map { String(format: "%.1f", $0.usagePercent) } ?? "—",
                        unit: "%",
                        detail: "User-space IOAccelerator",
                        hue: ArgusTheme.gpu,
                        series: recent.compactMap(\.gpu?.usagePercent)
                    )
                    ArgusMetric(
                        label: "NPU (ANE)",
                        value: snap?.npu.map { String(format: "%.1f", $0.usagePercent) } ?? "—",
                        unit: "%",
                        detail: "Planned via helper / IOReport"
                    )
                    ArgusMetric(
                        label: "Thermal",
                        value: snap?.thermal.map { String(format: "%.1f", $0.celsius) } ?? "—",
                        unit: "°C",
                        detail: snap?.thermal?.sensor,
                        hue: ArgusTheme.temperature,
                        series: recent.compactMap(\.thermal?.celsius)
                    )
                    ArgusMetric(
                        label: "Display brightness",
                        value: snap?.brightness.map { String(format: "%.0f", $0.level * 100) } ?? "—",
                        unit: "%",
                        detail: "Primary display"
                    )
                }
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Hardware")
    }

    private func memoryState(_ pressure: MemoryMetrics.Pressure?) -> ArgusTheme.ValueState {
        switch pressure {
        case .critical: .bad
        case .warning: .warn
        default: .normal
        }
    }

    // MARK: Local AI (M9 placeholder — clean empty state, no illustration)

    // MARK: Ports

    private var filteredPorts: [PortEntry] {
        let query = portQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return runtime.ports }
        return runtime.ports.filter { entry in
            "\(entry.port)".contains(query)
                || entry.processName.lowercased().contains(query)
                || (entry.project?.lowercased().contains(query) ?? false)
                || (entry.gitBranch?.lowercased().contains(query) ?? false)
                || entry.transport.rawValue.contains(query)
        }
    }

    private var portsContent: some View {
        let conflicts = PortMonitor.conflictingPorts(in: runtime.ports)
        return List(filteredPorts) { entry in
            portRow(entry, isConflict: conflicts.contains(entry.port))
        }
        .listStyle(.plain)
        .searchable(text: $portQuery, prompt: "Filter by port, process, project, or branch")
        .navigationTitle("Ports")
    }

    private func portRow(_ entry: PortEntry, isConflict: Bool) -> some View {
        HStack(spacing: ArgusTheme.Space.md) {
            Text(verbatim: ":\(entry.port)")
                .font(.body.monospaced().weight(.medium))
                .frame(width: 72, alignment: .leading)
            ArgusNeutralTag(text: entry.transport == .tcp ? "TCP" : "UDP")
            if isConflict {
                ArgusNeutralTag(text: "Conflict")
            }
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text(entry.project ?? entry.processName)
                        .font(.body.weight(.medium))
                    if let branch = entry.gitBranch {
                        Text(verbatim: branch)
                            .font(.caption.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(entry.processName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(verbatim: "pid \(entry.pid)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if runtime.inlineConfirmStopPID == entry.pid {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: "Stop \(entry.processName) (pid \(entry.pid))?")
                        .font(.caption)
                        .lineLimit(1)
                    Button("Stop") {
                        runtime.stopPort(entry, confirmedSystem: true)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .fontWeight(.semibold)
                    .buttonStyle(.plain)
                    Button("Stop tree") {
                        runtime.stopPortTree(entry, confirmedSystem: true)
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .buttonStyle(.plain)
                    Button("Cancel") {
                        runtime.inlineConfirmStopPID = nil
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Button("Stop") {
                    runtime.inlineConfirmStopPID = entry.pid
                }
                .foregroundStyle(ArgusTheme.bad)
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .frame(minHeight: runtime.dataDensity.rowHeight)
    }

    // MARK: Updates (Homebrew)

    private var updatesContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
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

                    HStack(spacing: ArgusTheme.Space.sm) {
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
                                Label(
                                    copiedUpgradeCmd ? "Copied" : "Copy Upgrade Command",
                                    systemImage: copiedUpgradeCmd ? "checkmark" : "doc.on.doc"
                                )
                            }
                            .controlSize(.small)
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
                        .buttonStyle(.borderedProminent)
                        .disabled(runtime.isCheckingUpdates)
                    }
                }

                if let error = runtime.updatesError {
                    ArgusPanel(padding: ArgusTheme.Space.md) {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(ArgusTheme.warn)
                            .font(.callout)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                updatesPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Updates")
    }

    @ViewBuilder
    private var updatesPanel: some View {
        ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            if runtime.outdatedPackages.isEmpty && !runtime.isCheckingUpdates {
                VStack(spacing: ArgusTheme.Space.xs) {
                    Text(runtime.lastUpdatesCheck == nil ? "Not checked yet" : "All up to date")
                        .font(.callout.weight(.medium))
                    Text(
                        runtime.lastUpdatesCheck == nil
                            ? "Check Updates scans your local Homebrew installation."
                            : "No outdated formulae or casks found."
                    )
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, ArgusTheme.Space.xl)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(runtime.outdatedPackages.enumerated()), id: \.element.id) { index, pkg in
                        if index > 0 {
                            Divider()
                        }
                        HStack(spacing: ArgusTheme.Space.sm) {
                            Text(pkg.name)
                                .font(.body.weight(.medium))
                            ArgusNeutralTag(text: pkg.isCask ? "Cask" : "Formula")
                            Spacer()
                            Text("\(pkg.installedVersion)  →  \(pkg.currentVersion)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, ArgusTheme.Space.xs)
                        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
                    }
                }
            }
        }
    }

    // MARK: Alerts

    private var alertsContent: some View {
        ScrollView {
            ArgusPanel(padding: runtime.dataDensity.panelPadding) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: ArgusTheme.Space.xs) {
                        Text("Recent Alerts")
                            .font(.subheadline.weight(.semibold))
                        Text("\(runtime.recentAlerts.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .padding(.bottom, ArgusTheme.Space.xs)

                    if runtime.recentAlerts.isEmpty {
                        Text("No alerts in this session.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.vertical, ArgusTheme.Space.xl)
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(Array(runtime.recentAlerts.enumerated()), id: \.element.id) { index, event in
                            if index > 0 {
                                Divider()
                            }
                            HStack(spacing: ArgusTheme.Space.sm) {
                                Rectangle()
                                    .fill(event.severity == .critical ? ArgusTheme.bad : ArgusTheme.warn)
                                    .frame(width: 6, height: 6)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(event.title)
                                        .font(.caption.weight(.medium))
                                    Text(event.message)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                Text(TelemetryFormat.relativeTime(from: event.timestamp))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, ArgusTheme.Space.xs)
                        }
                    }
                }
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Alerts")
    }

    // MARK: Remote / Host Mode

    private var remoteContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                ArgusPanel(padding: runtime.dataDensity.panelPadding) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        Text("Host Mode")
                            .font(.headline)
                        Toggle("Enable Host Mode (Tier 1 LAN & Tailscale)", isOn: Binding(
                            get: { runtime.isHostModeEnabled },
                            set: { runtime.setHostMode(enabled: $0) }
                        ))
                        Toggle("Allow paired viewers to stop dev servers", isOn: Binding(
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
                                .foregroundStyle(ArgusTheme.bad)
                        }
                    }
                }

                if runtime.isHostModeEnabled, let payload = runtime.pairingPayload {
                    ArgusPanel(padding: runtime.dataDensity.panelPadding) {
                        HStack(alignment: .top, spacing: ArgusTheme.Space.xl) {
                            VStack(spacing: ArgusTheme.Space.sm) {
                                if let json = runtime.pairingJSON, let qr = QRCodeRenderer.image(from: json) {
                                    Image(nsImage: qr)
                                        .interpolation(.none)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 200, height: 200)
                                        .padding(ArgusTheme.Space.xs)
                                        .background(.white, in: RoundedRectangle(cornerRadius: ArgusTheme.Radius.md))
                                }
                                Text("Scan with Argus companion apps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }

                            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                                HStack(spacing: ArgusTheme.Space.xs) {
                                    Rectangle()
                                        .fill(runtime.connectedViewers > 0 ? ArgusTheme.ok : ArgusTheme.hairline)
                                        .frame(width: 6, height: 6)
                                    Text(
                                        runtime.connectedViewers > 0
                                            ? "\(runtime.connectedViewers) viewer connected"
                                            : "Waiting for viewer"
                                    )
                                    .font(.subheadline.weight(.semibold))
                                    Spacer()
                                    Button("Refresh IPs") {
                                        runtime.refreshPairingAddresses()
                                    }
                                    .controlSize(.small)
                                }

                                LabeledContent("Port", value: "\(payload.port)")
                                    .font(.callout.monospacedDigit())
                                LabeledContent(
                                    "Permission",
                                    value: payload.perm == .rw ? "Read-write (stop allowed)" : "Read-only"
                                )
                                .font(.callout)

                                VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                                    Text("Candidate hosts")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    ForEach(payload.hosts, id: \.self) { host in
                                        HStack(spacing: ArgusTheme.Space.xs) {
                                            Text(host)
                                                .font(.callout.monospaced())
                                            ArgusNeutralTag(
                                                text: NetworkAddressDetector.isTailscaleIPv4(host) ? "Tailscale" : "LAN"
                                            )
                                        }
                                    }
                                }

                                VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                                    Text("TLS fingerprint (SHA-256)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                    Text(payload.fp)
                                        .font(.caption2.monospaced())
                                        .textSelection(.enabled)
                                        .lineLimit(2)
                                }

                                HStack(spacing: ArgusTheme.Space.sm) {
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
                                        Label(
                                            copiedJSON ? "Copied" : "Copy Pairing JSON",
                                            systemImage: copiedJSON ? "checkmark" : "doc.on.doc"
                                        )
                                    }
                                    .buttonStyle(.borderedProminent)

                                    Button("Rotate Token", role: .destructive) {
                                        runtime.rotatePairingToken()
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Remote / Host Mode")
    }
}

// MARK: - Settings (shared by the sidebar section and the ⌘, scene)

struct SettingsContentView: View {
    @Bindable var runtime: AppRuntime
    @State private var licenseKeyInput: String = ""
    @State private var analyticsEndpointInput: String = ""
    @State private var signalingEndpointInput: String = ""
    @State private var proRelayEndpointInput: String = ""
    @State private var loadedEndpoints: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        Text("General")
                            .font(.headline)
                        Toggle("Launch Argus at Login", isOn: Binding(
                            get: { runtime.launchAtLoginEnabled },
                            set: { runtime.setLaunchAtLogin($0) }
                        ))
                        Text("Starts Argus quietly in the menu bar when you sign in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack {
                            Text("Density")
                            Spacer()
                            Picker(
                                "Density",
                                selection: Binding(
                                    get: { runtime.dataDensity },
                                    set: { runtime.setDataDensity($0) }
                                )
                            ) {
                                ForEach(ArgusTheme.DataDensity.allCases) { density in
                                    Text(density.rawValue).tag(density)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 180)
                        }
                        Text("Dense tightens rows and panel padding; type sizes never change.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        HStack {
                            Text("License & Tier")
                                .font(.headline)
                            Spacer()
                            ArgusNeutralTag(
                                text: runtime.effectiveLicenseState.tier == .pro ? "Pro" : "Free"
                            )
                        }

                        switch runtime.effectiveLicenseState {
                        case .free:
                            HStack(spacing: ArgusTheme.Space.sm) {
                                SecureField("Lemon Squeezy License Key", text: $licenseKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                Button(runtime.isActivatingLicense ? "Checking…" : "Activate") {
                                    runtime.activateLicense(key: licenseKeyInput)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(
                                    runtime.isActivatingLicense
                                        || licenseKeyInput.trimmingCharacters(in: .whitespaces).isEmpty
                                )
                            }
                            Text("Free includes local monitoring, dev toolkit, CSV/JSON export, and LAN/Tailscale Fleet View.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        case let .pro(maskedKey, _, graceUntil):
                            LabeledContent("Active key", value: maskedKey)
                                .font(.callout.monospaced())
                            LabeledContent(
                                "Offline grace until",
                                value: graceUntil.formatted(date: .abbreviated, time: .omitted)
                            )
                            .font(.callout)
                            Button("Deactivate License", role: .destructive) {
                                runtime.clearLicense()
                            }
                            .controlSize(.small)
                        case let .graceExpired(maskedKey):
                            Text("Offline grace expired for \(maskedKey). Reconnect and reactivate to continue Pro features.")
                                .font(.caption)
                                .foregroundStyle(ArgusTheme.warn)
                            HStack(spacing: ArgusTheme.Space.sm) {
                                SecureField("License Key", text: $licenseKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                Button("Revalidate") {
                                    runtime.activateLicense(key: licenseKeyInput)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }

                        if let message = runtime.licenseMessage {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        Text("Alerts")
                            .font(.headline)
                        ForEach(runtime.alertRules) { rule in
                            Toggle(isOn: Binding(
                                get: { rule.isEnabled },
                                set: { runtime.setAlertRuleEnabled(id: rule.id, enabled: $0) }
                            )) {
                                HStack(spacing: ArgusTheme.Space.xs) {
                                    Text(rule.name)
                                    Text(rule.severity.rawValue)
                                        .font(.caption2)
                                        .foregroundStyle(rule.severity == .critical ? ArgusTheme.bad : ArgusTheme.warn)
                                }
                            }
                        }

                        if !runtime.recentAlerts.isEmpty {
                            Divider()
                            Text("Recent alerts")
                                .font(.subheadline.weight(.semibold))
                            ForEach(runtime.recentAlerts.prefix(5)) { event in
                                HStack(spacing: ArgusTheme.Space.xs) {
                                    Rectangle()
                                        .fill(event.severity == .critical ? ArgusTheme.bad : ArgusTheme.warn)
                                        .frame(width: 6, height: 6)
                                    Text("\(event.title): \(event.message)")
                                        .font(.caption)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(TelemetryFormat.relativeTime(from: event.timestamp))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }

                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        Text("Cloud & Remote Endpoints (Optional)")
                            .font(.headline)
                        TextField("Analytics Ping URL (https://…)", text: $analyticsEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        TextField("Tier 2 Signaling URL (wss://…)", text: $signalingEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        TextField("Tier 3 Pro Relay URL (wss://…)", text: $proRelayEndpointInput)
                            .textFieldStyle(.roundedBorder)
                        HStack(spacing: ArgusTheme.Space.md) {
                            Button("Save Endpoints") {
                                runtime.saveRemoteEndpoints(
                                    analytics: analyticsEndpointInput,
                                    signaling: signalingEndpointInput,
                                    relay: proRelayEndpointInput
                                )
                            }
                            if let message = runtime.endpointsMessage {
                                Text(message)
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

                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        Text("Privacy")
                            .font(.headline)
                        Toggle("Share usage with my devices", isOn: Binding(
                            get: { runtime.shareUsageWithDevices },
                            set: { runtime.setShareUsageWithDevices($0) }
                        ))
                        Text("Off by default. Coding-agent usage logs stay on this Mac unless you opt in.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Divider()
                        Toggle("Disable Anonymous Active-Device Ping", isOn: Binding(
                            get: { runtime.analyticsOptOut },
                            set: { runtime.setAnalyticsOptOut($0) }
                        ))
                        Text("When enabled (default), Argus sends at most once every 24h only `{ \"install_id\": \"<uuid-v4>\", \"platform\": \"macos\" }` — no hardware, IP, or telemetry data ever leaves your Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                ArgusPanel(padding: ArgusTheme.Space.lg) {
                    VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                        HStack {
                            Text("Local SQLite Database")
                                .font(.headline)
                            Spacer()
                            Button("Run Rollup & Prune") {
                                Task { await runtime.runMaintenanceNow() }
                            }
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
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Settings")
    }
}

// MARK: - Chart panel helpers

/// Panel with a title row and an inline line-label row (no Charts legend for
/// ≤ 2 series — lines are labelled directly per SYSTEM.md §4).
private struct ChartPanel<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        ArgusPanel(padding: ArgusTheme.Space.lg) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                content
            }
        }
    }
}

private struct ChartPanelLegend: View {
    let entries: [(label: String, color: Color, dashed: Bool)]

    var body: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            ForEach(entries, id: \.label) { entry in
                HStack(spacing: ArgusTheme.Space.xs) {
                    LineSwatch(color: entry.color, dashed: entry.dashed)
                    Text(entry.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// A 12×2 line swatch; dashed renders three 3×2 dashes (glyph geometry, like
/// the 6×6 status square — not layout spacing).
private struct LineSwatch: View {
    let color: Color
    let dashed: Bool

    var body: some View {
        if dashed {
            HStack(spacing: 2) {
                Rectangle().fill(color).frame(width: 3, height: 2)
                Rectangle().fill(color).frame(width: 3, height: 2)
                Rectangle().fill(color).frame(width: 3, height: 2)
            }
        } else {
            Rectangle().fill(color).frame(width: 12, height: 2)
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
