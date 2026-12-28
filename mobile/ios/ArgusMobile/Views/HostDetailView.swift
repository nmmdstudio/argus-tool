import ArgusShared
import Charts
import SwiftUI

/// Live telemetry and listening ports for one paired Mac.
struct HostDetailView: View {
    let host: PairedHost
    let hostStore: HostStore

    @State private var session = HostSession()
    /// Bumped by the Retry button to restart the connection task immediately.
    @State private var connectionAttempt = 0
    @State private var stopCandidate: PortEntry?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                statusSection
                if let snapshot = session.snapshot {
                    MetricGrid(snapshot: snapshot)
                        .opacity(session.isConnected ? 1 : 0.5)
                    HistoryCard(cpu: session.cpuHistory, memory: session.memoryHistory)
                        .opacity(session.isConnected ? 1 : 0.5)
                } else {
                    waitingPlaceholder
                }
                portsSection
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: connectionAttempt) {
            await session.run(host: host, token: hostStore.token(for: host))
        }
        .onDisappear {
            Task { await session.disconnect() }
        }
        .confirmationDialog(
            stopCandidate.map { "Stop \($0.processName)?" } ?? "",
            isPresented: Binding(
                get: { stopCandidate != nil },
                set: { if !$0 { stopCandidate = nil } }
            ),
            titleVisibility: .visible,
            presenting: stopCandidate
        ) { entry in
            Button("Stop Process", role: .destructive) {
                Task { await session.stop(entry) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(verbatim: "\(host.name) will terminate \(entry.processName) (PID \(entry.pid)), which is listening on port \(entry.port). Unsaved work in that process may be lost.")
        }
    }

    // MARK: - Status

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ConnectionStatusPill(state: session.state)
                if let permission = session.permission {
                    PermissionBadge(permission: permission)
                }
                Spacer(minLength: 0)
            }

            if let remote = remoteSummary {
                Text(remote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if !session.isConnected, let failure = session.lastFailure {
                failureMessage(failure)
            }

            if let notice = session.notice {
                NoticeBanner(notice: notice) {
                    session.notice = nil
                }
            }
        }
    }

    @ViewBuilder
    private func failureMessage(_ failure: HostSession.Failure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            switch failure {
            case .missingToken:
                Text("The pairing token for \(host.name) is missing from this device's Keychain. Remove this Mac and pair it again.")
                Spacer(minLength: 0)

            case let .connection(detail):
                VStack(alignment: .leading, spacing: 2) {
                    Text("Can't reach \(host.name). Check that Argus Host Mode is on and that this device is on the same network or Tailscale. Retrying automatically.")
                    Text(detail)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("Retry") {
                    connectionAttempt += 1
                }
                .fontWeight(.semibold)
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .font(.footnote)
    }

    private var remoteSummary: String? {
        var parts: [String] = []
        if let name = session.remoteName, !name.isEmpty, name != host.name {
            parts.append(name)
        }
        if let platform = session.remotePlatform, !platform.isEmpty {
            parts.append(TelemetryFormat.platformName(platform))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var waitingPlaceholder: some View {
        ContentUnavailableView {
            Label("Waiting for Telemetry", systemImage: "waveform.path.ecg")
        } description: {
            Text("Live metrics appear here once \(host.name) starts streaming.")
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Ports

    private var portsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Listening Ports")
                    .font(.headline)
                Spacer()
                if !session.ports.isEmpty {
                    Text(verbatim: "\(session.ports.count)")
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            VStack(spacing: 0) {
                if session.ports.isEmpty {
                    Text(session.isConnected ? "No listening ports reported." : "Ports appear once connected.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(session.ports) { entry in
                        PortRow(
                            entry: entry,
                            canStop: session.permission == .rw,
                            isStopping: session.pendingStops.contains(entry.pid)
                        ) {
                            stopCandidate = entry
                        }
                        if entry.id != session.ports.last?.id {
                            Divider()
                                .padding(.leading, 14)
                        }
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            if session.permission == .ro {
                Text("This pairing is read-only. To stop processes from here, allow remote stop in Argus on the Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Connection status

/// Capsule showing the connection state, the address in use, and whether that address is
/// reached over Tailscale or the local network.
private struct ConnectionStatusPill: View {
    let state: SyncConnectionState

    var body: some View {
        HStack(spacing: 8) {
            if case .connecting = state {
                ProgressView()
                    .controlSize(.small)
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: 9, height: 9)
            }
            Text(title)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            if let route {
                Label(route.rawValue, systemImage: route.systemImage)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .foregroundStyle(routeTint(route))
                    .background(routeTint(route).opacity(0.15), in: Capsule())
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, route == nil ? 12 : 6)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private var activeHost: String? {
        switch state {
        case let .connecting(host), let .connected(host): host
        case .disconnected, .failed: nil
        }
    }

    private var route: NetworkRoute? {
        activeHost.map(NetworkRoute.init(host:))
    }

    private var title: String {
        switch state {
        case .disconnected: "Disconnected"
        case let .connecting(host): "Connecting to \(host)…"
        case let .connected(host): host
        case .failed: "Connection failed"
        }
    }

    private var tint: Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .failed: .red
        case .disconnected: .gray
        }
    }

    private func routeTint(_ route: NetworkRoute) -> Color {
        switch route {
        case .tailscale: .indigo
        case .lan: .blue
        }
    }
}

private struct NoticeBanner: View {
    let notice: HostSession.Notice
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Label(notice.text, systemImage: notice.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(notice.isError ? Color.red : Color.green)
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Metric cards

/// Two-column grid of metric cards. CPU, memory and network are always present; GPU, NPU,
/// thermal and brightness cards appear only when the host reports them.
private struct MetricGrid: View {
    let snapshot: SystemSnapshot

    private enum Metric: Hashable {
        case cpu, memory, network, gpu, npu, thermal, brightness
    }

    private var rows: [[Metric]] {
        var metrics: [Metric] = [.cpu, .memory, .network]
        if snapshot.gpu != nil { metrics.append(.gpu) }
        if snapshot.npu != nil { metrics.append(.npu) }
        if snapshot.thermal != nil { metrics.append(.thermal) }
        if snapshot.brightness != nil { metrics.append(.brightness) }
        return stride(from: 0, to: metrics.count, by: 2).map {
            Array(metrics[$0..<min($0 + 2, metrics.count)])
        }
    }

    var body: some View {
        // `Grid` (not `LazyVGrid`) so both cards in a row share the taller card's height.
        Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(rows, id: \.self) { row in
                GridRow {
                    ForEach(row, id: \.self) { metric in
                        card(for: metric)
                    }
                    if row.count == 1 {
                        Color.clear
                            .gridCellUnsizedAxes([.horizontal, .vertical])
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func card(for metric: Metric) -> some View {
        switch metric {
        case .cpu:
            MetricCard(title: "CPU", systemImage: "cpu", tint: .blue) {
                MetricValue(TelemetryFormat.percent(snapshot.cpu.usagePercent))
            }

        case .memory:
            MetricCard(title: "Memory", systemImage: "memorychip", tint: .purple) {
                MetricValue(
                    TelemetryFormat.gigabytes(snapshot.memory.usedBytes),
                    detail: "/ \(TelemetryFormat.gigabytes(snapshot.memory.totalBytes)) GB"
                )
                PressureBadge(pressure: snapshot.memory.pressure)
            }

        case .network:
            MetricCard(title: "Network", systemImage: "network", tint: .teal) {
                NetworkRateLine(
                    systemImage: "arrow.down",
                    label: "Download",
                    rate: snapshot.network.bytesPerSecondIn
                )
                NetworkRateLine(
                    systemImage: "arrow.up",
                    label: "Upload",
                    rate: snapshot.network.bytesPerSecondOut
                )
            }

        case .gpu:
            if let gpu = snapshot.gpu {
                MetricCard(title: "GPU", systemImage: "square.stack.3d.up", tint: .green) {
                    MetricValue(TelemetryFormat.percent(gpu.usagePercent))
                }
            }

        case .npu:
            if let npu = snapshot.npu {
                MetricCard(title: "Neural Engine", systemImage: "brain", tint: .pink) {
                    MetricValue(TelemetryFormat.percent(npu.usagePercent))
                }
            }

        case .thermal:
            if let thermal = snapshot.thermal {
                MetricCard(title: "Thermal", systemImage: "thermometer.medium", tint: .orange) {
                    MetricValue(TelemetryFormat.celsius(thermal.celsius))
                    Text(thermal.sensor)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

        case .brightness:
            if let brightness = snapshot.brightness {
                MetricCard(title: "Brightness", systemImage: "sun.max", tint: .yellow) {
                    MetricValue(TelemetryFormat.percent(brightness.level * 100))
                }
            }
        }
    }
}

private struct MetricCard<Content: View>: View {
    let title: String
    let systemImage: String
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(tint)
                .lineLimit(1)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Large live number with an optional smaller trailing detail (`9.4` + `/ 16.0 GB`).
private struct MetricValue: View {
    let value: String
    let detail: String?

    init(_ value: String, detail: String? = nil) {
        self.value = value
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(value)
                .font(.title2.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }
}

private struct NetworkRateLine: View {
    let systemImage: String
    let label: String
    let rate: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            Text(TelemetryFormat.byteRate(rate))
                .font(.body.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(TelemetryFormat.byteRate(rate))")
    }
}

private struct PressureBadge: View {
    let pressure: MemoryMetrics.Pressure

    var body: some View {
        Text(pressure.label)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.15), in: Capsule())
            .accessibilityLabel("Memory pressure \(pressure.label)")
    }

    private var tint: Color {
        switch pressure {
        case .nominal: .green
        case .warning: .orange
        case .critical: .red
        }
    }
}

// MARK: - History sparklines

private struct HistoryCard: View {
    let cpu: [HostSession.Sample]
    let memory: [HostSession.Sample]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Sparkline(title: "CPU", samples: cpu, tint: .blue)
            Divider()
            Sparkline(title: "Memory", samples: memory, tint: .purple)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// Rolling line of the last `HostSession.historyCapacity` samples on a fixed 0–100 % scale.
/// New samples enter from the right so the line scrolls rather than rescaling.
private struct Sparkline: View {
    let title: String
    let samples: [HostSession.Sample]
    let tint: Color

    private var xDomain: ClosedRange<Int> {
        let latest = samples.last?.id ?? HostSession.historyCapacity
        return (latest - HostSession.historyCapacity + 1)...latest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(samples.last.map { TelemetryFormat.percent($0.value) } ?? "–")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Chart(samples) { sample in
                AreaMark(
                    x: .value("Sample", sample.id),
                    y: .value(title, sample.value)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(
                    LinearGradient(
                        colors: [tint.opacity(0.3), tint.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                LineMark(
                    x: .value("Sample", sample.id),
                    y: .value(title, sample.value)
                )
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .foregroundStyle(tint)
            }
            .chartXScale(domain: xDomain)
            .chartYScale(domain: 0...100)
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                    AxisGridLine()
                    AxisValueLabel {
                        if let percent = value.as(Int.self) {
                            Text(verbatim: "\(percent)%")
                                .monospacedDigit()
                        }
                    }
                }
            }
            .frame(height: 72)
            .accessibilityLabel("\(title) usage, last \(samples.count) samples")
        }
    }
}

// MARK: - Ports

private struct PortRow: View {
    let entry: PortEntry
    let canStop: Bool
    let isStopping: Bool
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: ":\(entry.port)")
                    .font(.subheadline.weight(.semibold).monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .foregroundStyle(.tint)
                    .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(entry.transport.rawValue.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
            }
            .frame(minWidth: 68, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.processName)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(verbatim: "PID \(entry.pid)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let project = entry.project, !project.isEmpty {
                        Label(project, systemImage: "folder.fill")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .foregroundStyle(.secondary)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                }
            }

            Spacer(minLength: 0)

            if canStop {
                if isStopping {
                    ProgressView()
                        .controlSize(.small)
                        .frame(minWidth: 44)
                } else {
                    Button("Stop", systemImage: "stop.fill", role: .destructive, action: onStop)
                        .labelStyle(.titleOnly)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityLabel("Stop \(entry.processName)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
