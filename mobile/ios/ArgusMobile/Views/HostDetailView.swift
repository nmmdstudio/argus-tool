import ArgusShared
import Charts
import SwiftUI

/// Live telemetry and listening ports for one paired Mac.
///
/// Layering (docs/design/DESIGN.md §2): the ambient canvas sits at the back; metric cards,
/// sparklines and the ports list are solid content; only the connection / route / permission
/// pills float above the scrolling content as glass.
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
                messages
                if let snapshot = session.snapshot {
                    // Stale values lose their colour rather than their opacity: the numbers stay
                    // fully legible while the semantic colours stop claiming to be current.
                    MetricGrid(snapshot: snapshot)
                        .saturation(session.isConnected ? 1 : 0)
                    HistoryCard(
                        cpu: session.cpuHistory,
                        memory: session.memoryHistory,
                        memoryTint: ArgusTheme.memoryPressure(snapshot.memory.pressure)
                    )
                    .saturation(session.isConnected ? 1 : 0)
                } else {
                    waitingPlaceholder
                }
                portsSection
            }
            .padding(.horizontal)
            .padding(.top, 8)
            .padding(.bottom)
        }
        .background {
            ArgusAmbientBackground()
        }
        .argusSoftScrollEdge()
        .argusFloatingHeader {
            HostHeaderPills(
                state: session.state,
                permission: session.permission,
                showsRetry: showsRetry
            ) {
                connectionAttempt += 1
            }
        }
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

    /// Retrying only helps when the host was unreachable; a missing token needs re-pairing.
    private var showsRetry: Bool {
        guard !session.isConnected, case .connection = session.lastFailure else {
            return false
        }
        return true
    }

    // MARK: - Messages

    @ViewBuilder
    private var messages: some View {
        let failure = session.isConnected ? nil : session.lastFailure
        if failure != nil || session.notice != nil || remoteSummary != nil || !session.activeAlerts.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                if let remoteSummary {
                    Text(remoteSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                if !session.activeAlerts.isEmpty {
                    alertCards
                }
                if let failure {
                    failureMessage(failure)
                }
                if let notice = session.notice {
                    NoticeBanner(notice: notice) {
                        session.notice = nil
                    }
                }
            }
        }
    }

    // MARK: - Alerts (content layer: solid semantic tinted cards, never glass)

    /// Sustained-threshold alerts, newest first. Colour is never the only signal:
    /// each card carries a severity text badge, and the whole block desaturates with
    /// the metrics when the link drops (stale ≠ live, DESIGN.md §1.1.5).
    private var alertCards: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Alerts")
                    .font(.headline)
                Spacer()
                if session.activeAlerts.count > 1 {
                    Button("Clear", action: { session.clearAlerts() })
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .frame(
                            minWidth: ArgusTheme.minimumHitTarget,
                            minHeight: ArgusTheme.minimumHitTarget
                        )
                        .contentShape(.rect)
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear all alerts")
                }
            }
            .padding(.horizontal, 4)

            ForEach(session.activeAlerts) { event in
                AlertCard(event: event) {
                    session.dismissAlert(event.id)
                }
            }
        }
        .saturation(session.isConnected ? 1 : 0)
    }

    private func failureMessage(_ failure: HostSession.Failure) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ArgusTheme.destructive)
            VStack(alignment: .leading, spacing: 4) {
                switch failure {
                case .missingToken:
                    Text("The pairing token for \(host.name) is missing from this device's Keychain. Remove this Mac and pair it again.")

                case let .connection(detail):
                    Text("Can't reach \(host.name). Check that Argus Host Mode is on and that this device is on the same network or Tailscale. Retrying automatically.")
                    Text(detail)
                        .foregroundStyle(.secondary)
                }
                if session.snapshot != nil {
                    Text("Showing the last values received.")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.footnote)
        .padding(14)
        .argusContentCard(cornerRadius: 16)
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
        .argusContentCard()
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
            .padding(.horizontal, 4)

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
            .argusContentCard()

            if session.permission == .ro {
                Text("This pairing is read-only. To stop processes from here, allow remote stop in Argus on the Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }
}

// MARK: - Floating header (chrome layer: glass)

/// Connection state, route and permission as sibling glass pills that float above the
/// scrolling telemetry. They share one container so they blend instead of stacking glass.
private struct HostHeaderPills: View {
    let state: SyncConnectionState
    let permission: SyncPermission?
    let showsRetry: Bool
    let onRetry: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ArgusGlassContainer(spacing: 10) {
            HStack(spacing: 8) {
                statusPill
                if let route {
                    routePill(route)
                }
                if let permission {
                    permissionPill(permission)
                }
                Spacer(minLength: 0)
                if showsRetry {
                    Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
                        .font(.subheadline.weight(.medium))
                        .argusGlassButtonStyle()
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .animation(reduceMotion ? nil : .smooth, value: state)
        .animation(reduceMotion ? nil : .smooth, value: permission)
    }

    private var statusPill: some View {
        HStack(spacing: 8) {
            if case .connecting = state {
                ProgressView()
                    .controlSize(.small)
            } else {
                Circle()
                    .fill(ArgusTheme.connection(state))
                    .frame(width: 9, height: 9)
            }
            Text(title)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .argusGlassSurface()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityTitle)
    }

    private func routePill(_ route: NetworkRoute) -> some View {
        Label(route.rawValue, systemImage: route.systemImage)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ArgusTheme.route(route))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize()
            .argusGlassSurface()
            .accessibilityLabel("Connected over \(route.rawValue)")
    }

    private func permissionPill(_ permission: SyncPermission) -> some View {
        Label(permission.badge, systemImage: permission == .rw ? "lock.open.fill" : "lock.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(ArgusTheme.permission(permission))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .fixedSize()
            .argusGlassSurface()
            .accessibilityLabel(permission == .rw ? "Remote stop allowed" : "Read-only")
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

    private var accessibilityTitle: String {
        switch state {
        case let .connected(host): "Connected to \(host)"
        default: title
        }
    }
}

// MARK: - Alerts (content layer)

/// One sustained-threshold alert as a solid, semantically tinted card: severity icon and
/// badge carry the colour, the title and message carry the meaning, the timestamp grounds
/// it in time, and the ✕ dismisses exactly this alert. Solid fill — no glass on content.
private struct AlertCard: View {
    let event: AlertEvent
    let onDismiss: () -> Void

    /// Critical = destructive red, warning = orange (DESIGN.md §1.3 semantic roles).
    private var tint: Color {
        event.severity == .critical ? ArgusTheme.destructive : .orange
    }

    private var systemImage: String {
        event.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(event.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(event.severity.rawValue.capitalized)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .foregroundStyle(tint)
                        .background(tint.opacity(0.15), in: Capsule())
                }
                Text(event.message)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                Text(event.timestamp, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: ArgusTheme.minimumHitTarget, height: ArgusTheme.minimumHitTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss alert: \(event.title)")
        }
        .padding(14)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Notices (content layer)

private struct NoticeBanner: View {
    let notice: HostSession.Notice
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Label(notice.text, systemImage: notice.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(notice.isError ? ArgusTheme.destructive : ArgusTheme.positive)
            Spacer(minLength: 0)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: ArgusTheme.minimumHitTarget, height: ArgusTheme.minimumHitTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14)
        .padding(.trailing, 2)
        .argusContentCard(cornerRadius: 16)
    }
}

// MARK: - Metric cards (content layer: solid, never glass)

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
            MetricCard(title: "CPU", systemImage: "cpu", tint: ArgusTheme.cpu) {
                MetricValue(TelemetryFormat.percent(snapshot.cpu.usagePercent))
            }

        case .memory:
            let pressure = snapshot.memory.pressure
            MetricCard(title: "Memory", systemImage: "memorychip", tint: ArgusTheme.memoryPressure(pressure)) {
                MetricValue(
                    TelemetryFormat.gigabytes(snapshot.memory.usedBytes),
                    detail: "/ \(TelemetryFormat.gigabytes(snapshot.memory.totalBytes)) GB"
                )
                PressureBadge(pressure: pressure)
            }

        case .network:
            MetricCard(title: "Network", systemImage: "network", tint: ArgusTheme.networkDownload) {
                NetworkRateLine(
                    systemImage: "arrow.down",
                    label: "Download",
                    tint: ArgusTheme.networkDownload,
                    rate: snapshot.network.bytesPerSecondIn
                )
                NetworkRateLine(
                    systemImage: "arrow.up",
                    label: "Upload",
                    tint: ArgusTheme.networkUpload,
                    rate: snapshot.network.bytesPerSecondOut
                )
            }

        case .gpu:
            if let gpu = snapshot.gpu {
                MetricCard(title: "GPU", systemImage: "square.stack.3d.up", tint: ArgusTheme.neutralMetric) {
                    MetricValue(TelemetryFormat.percent(gpu.usagePercent))
                }
            }

        case .npu:
            if let npu = snapshot.npu {
                MetricCard(title: "Neural Engine", systemImage: "brain", tint: ArgusTheme.neutralMetric) {
                    MetricValue(TelemetryFormat.percent(npu.usagePercent))
                }
            }

        case .thermal:
            if let thermal = snapshot.thermal {
                MetricCard(
                    title: "Thermal",
                    systemImage: "thermometer.medium",
                    tint: ArgusTheme.thermal(celsius: thermal.celsius)
                ) {
                    MetricValue(TelemetryFormat.celsius(thermal.celsius))
                    Text(thermal.sensor)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

        case .brightness:
            if let brightness = snapshot.brightness {
                MetricCard(title: "Brightness", systemImage: "sun.max", tint: ArgusTheme.neutralMetric) {
                    MetricValue(TelemetryFormat.percent(brightness.level * 100))
                }
            }
        }
    }
}

/// One KPI card. The title recedes (secondary text); only the icon carries the semantic colour,
/// so the value is the first thing the eye lands on.
private struct MetricCard<Content: View>: View {
    let title: String
    let systemImage: String
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(title)
                    .foregroundStyle(.secondary)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(tint)
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .argusContentCard()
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
                .font(.title.weight(.semibold))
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
    let tint: Color
    let rate: Int

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.bold))
                .foregroundStyle(tint)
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
        let tint = ArgusTheme.memoryPressure(pressure)
        Text(pressure.label)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(tint)
            .background(tint.opacity(0.15), in: Capsule())
            .accessibilityLabel("Memory pressure \(pressure.label)")
    }
}

// MARK: - History sparklines (content layer)

private struct HistoryCard: View {
    let cpu: [HostSession.Sample]
    let memory: [HostSession.Sample]
    let memoryTint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Sparkline(title: "CPU", samples: cpu, tint: ArgusTheme.cpu)
            Divider()
            Sparkline(title: "Memory", samples: memory, tint: memoryTint)
        }
        .padding(14)
        .argusContentCard()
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

// MARK: - Ports (content layer)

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
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .foregroundStyle(.primary)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .accessibilityLabel("Project \(project)")
                    }
                }
            }

            Spacer(minLength: 0)

            if canStop {
                if isStopping {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: ArgusTheme.minimumHitTarget, height: ArgusTheme.minimumHitTarget)
                        .accessibilityLabel("Stopping \(entry.processName)")
                } else {
                    // Destructive, so it only asks: the confirmation dialog does the stopping.
                    Button(role: .destructive, action: onStop) {
                        Text("Stop")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ArgusTheme.destructive.opacity(0.12), in: Capsule())
                            .frame(
                                minWidth: ArgusTheme.minimumHitTarget,
                                minHeight: ArgusTheme.minimumHitTarget
                            )
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(ArgusTheme.destructive)
                    .accessibilityLabel("Stop \(entry.processName)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }
}
