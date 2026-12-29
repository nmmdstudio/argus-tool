import ArgusShared
import Charts
import SwiftUI

/// Live telemetry and listening ports for one paired Mac.
///
/// v3 native-first (SYSTEM.md): everything sits on the system grouped background; cards are
/// solid system fills; the status line is a 6×6 square plus a word with neutral tags for
/// route and permission. Metric hues appear on icons and sparklines only — value text stays
/// `.primary`. Single-process stops confirm inline in the row, never in a modal.
struct HostDetailView: View {
    let host: PairedHost
    let hostStore: HostStore

    @State private var session = HostSession()
    /// Bumped by the Retry button to restart the connection task immediately.
    @State private var connectionAttempt = 0
    /// The port row currently showing its inline stop confirmation, if any.
    @State private var stopCandidate: PortEntry?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                statusLine
                messages
                if let snapshot = session.snapshot {
                    // Stale values lose their colour rather than their opacity: the numbers stay
                    // fully legible while the semantic colours stop claiming to be current.
                    MetricGrid(snapshot: snapshot)
                        .saturation(session.isConnected ? 1 : 0)
                    HistoryCard(cpu: session.cpuHistory, memory: session.memoryHistory)
                        .saturation(session.isConnected ? 1 : 0)
                } else {
                    waitingPlaceholder
                }
                portsSection
            }
            .padding(.horizontal, ArgusTheme.Space.lg)
            .padding(.top, ArgusTheme.Space.sm)
            .padding(.bottom, ArgusTheme.Space.lg)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .argusSoftScrollEdge()
        .navigationTitle(host.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: connectionAttempt) {
            await session.run(host: host, token: hostStore.token(for: host))
        }
        .onDisappear {
            Task { await session.disconnect() }
        }
    }

    /// Retrying only helps when the host was unreachable; a missing token needs re-pairing.
    private var showsRetry: Bool {
        guard !session.isConnected, case .connection = session.lastFailure else {
            return false
        }
        return true
    }

    // MARK: - Status line (SYSTEM.md §3.1)

    /// Connection word + square, route and permission as neutral tags, and Retry when it can
    /// help. Replaces the old floating glass pills with a plain top row.
    private var statusLine: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            ArgusStatusSquare(color: ArgusTheme.connection(session.state), word: statusWord)
            if let route {
                ArgusNeutralTag(route.rawValue)
            }
            if let permission = session.permission {
                ArgusNeutralTag(permission.badge)
            }
            Spacer(minLength: 0)
            if showsRetry {
                Button("Retry") {
                    connectionAttempt += 1
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minWidth: ArgusTheme.minimumHitTarget, minHeight: ArgusTheme.minimumHitTarget)
            }
        }
        .padding(.horizontal, ArgusTheme.Space.xs)
        .frame(minHeight: ArgusTheme.minimumHitTarget)
    }

    private var statusWord: String {
        switch session.state {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .failed: "Connection failed"
        }
    }

    private var activeHost: String? {
        switch session.state {
        case let .connecting(host), let .connected(host): host
        case .disconnected, .failed: nil
        }
    }

    private var route: NetworkRoute? {
        activeHost.map(NetworkRoute.init(host:))
    }

    // MARK: - Messages

    @ViewBuilder
    private var messages: some View {
        let failure = session.isConnected ? nil : session.lastFailure
        if failure != nil || session.notice != nil || remoteSummary != nil || !session.activeAlerts.isEmpty {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                if let remoteSummary {
                    Text(remoteSummary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ArgusTheme.Space.xs)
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

    // MARK: - Alerts

    /// Sustained-threshold alerts, newest first. Colour is never the only signal: each card
    /// carries a status square with a severity word, and the whole block desaturates with
    /// the metrics when the link drops (stale ≠ live).
    private var alertCards: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
            HStack(alignment: .firstTextBaseline) {
                Text("Alerts")
                    .font(.headline)
                Spacer()
                if session.activeAlerts.count > 1 {
                    Button("Clear", action: { session.clearAlerts() })
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, ArgusTheme.Space.sm)
                        .frame(
                            minWidth: ArgusTheme.minimumHitTarget,
                            minHeight: ArgusTheme.minimumHitTarget
                        )
                        .contentShape(.rect)
                        .accessibilityLabel("Clear all alerts")
                }
            }
            .padding(.horizontal, ArgusTheme.Space.xs)

            ForEach(session.activeAlerts) { event in
                AlertCard(event: event) {
                    session.dismissAlert(event.id)
                }
            }
        }
        .saturation(session.isConnected ? 1 : 0)
    }

    private func failureMessage(_ failure: HostSession.Failure) -> some View {
        HStack(alignment: .top, spacing: ArgusTheme.Space.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(ArgusTheme.destructive)
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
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
        .padding(ArgusTheme.Space.lg)
        .argusContentCard()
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
        .padding(.vertical, ArgusTheme.Space.md)
        .argusContentCard()
    }

    // MARK: - Ports

    private var portsSection: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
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
            .padding(.horizontal, ArgusTheme.Space.xs)

            VStack(spacing: 0) {
                if session.ports.isEmpty {
                    Text(session.isConnected ? "No listening ports reported." : "Ports appear once connected.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(ArgusTheme.Space.lg)
                } else {
                    ForEach(session.ports) { entry in
                        PortRow(
                            entry: entry,
                            canStop: session.permission == .rw,
                            isStopping: session.pendingStops.contains(entry.pid),
                            isConfirming: stopCandidate?.id == entry.id,
                            onStopRequested: { stopCandidate = entry },
                            onStopConfirmed: {
                                stopCandidate = nil
                                Task { await session.stop(entry) }
                            },
                            onStopCancelled: { stopCandidate = nil }
                        )
                        if entry.id != session.ports.last?.id {
                            Divider()
                                .padding(.leading, ArgusTheme.Space.lg)
                        }
                    }
                }
            }
            .argusContentCard()

            if session.permission == .ro {
                Text("This pairing is read-only. To stop processes from here, allow remote stop in Argus on the Mac.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, ArgusTheme.Space.xs)
            }
        }
    }
}

// MARK: - Alerts

/// One sustained-threshold alert as a neutral card: the severity icon and the status square
/// carry the colour, the title and message carry the meaning, and the timestamp grounds it
/// in time. No tinted surface — the card itself stays a plain content fill.
private struct AlertCard: View {
    let event: AlertEvent
    let onDismiss: () -> Void

    private var tint: Color {
        event.severity == .critical ? ArgusTheme.bad : ArgusTheme.warn
    }

    private var systemImage: String {
        event.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill"
    }

    private var severityWord: String {
        switch event.severity {
        case .warning: "Warning"
        case .critical: "Critical"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: ArgusTheme.Space.md) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(event.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    ArgusStatusSquare(color: tint, word: severityWord)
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
        .padding(ArgusTheme.Space.lg)
        .argusContentCard()
    }
}

// MARK: - Notices

private struct NoticeBanner: View {
    let notice: HostSession.Notice
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: ArgusTheme.Space.sm) {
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
        .padding(.leading, ArgusTheme.Space.lg)
        .padding(.trailing, ArgusTheme.Space.xs)
        .argusContentCard()
    }
}

// MARK: - Metric cards

/// Two-column grid of metric cards. CPU, memory and network are always present; GPU, NPU,
/// thermal and brightness cards appear only when the host reports them. Icon tints carry the
/// Activity Monitor metric hues; value text always stays `.primary`.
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
        Grid(horizontalSpacing: ArgusTheme.Space.md, verticalSpacing: ArgusTheme.Space.md) {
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
            MetricCard(title: "Memory", systemImage: "memorychip", tint: ArgusTheme.memory) {
                MetricValue(
                    TelemetryFormat.gigabytes(snapshot.memory.usedBytes),
                    detail: "/ \(TelemetryFormat.gigabytes(snapshot.memory.totalBytes)) GB"
                )
                ArgusStatusSquare(
                    color: ArgusTheme.memoryPressure(pressure),
                    word: pressure.label
                )
            }

        case .network:
            MetricCard(title: "Network", systemImage: "network", tint: ArgusTheme.network) {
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
                MetricCard(title: "GPU", systemImage: "square.stack.3d.up", tint: ArgusTheme.gpu) {
                    MetricValue(TelemetryFormat.percent(gpu.usagePercent))
                }
            }

        case .npu:
            if let npu = snapshot.npu {
                // No dedicated hue for the Neural Engine — the icon stays neutral.
                MetricCard(title: "Neural Engine", systemImage: "brain", tint: Color.secondary) {
                    MetricValue(TelemetryFormat.percent(npu.usagePercent))
                }
            }

        case .thermal:
            if let thermal = snapshot.thermal {
                MetricCard(
                    title: "Thermal",
                    systemImage: "thermometer.medium",
                    tint: ArgusTheme.temperature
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
                MetricCard(title: "Brightness", systemImage: "sun.max", tint: Color.secondary) {
                    MetricValue(TelemetryFormat.percent(brightness.level * 100))
                }
            }
        }
    }
}

/// One KPI card. The title recedes (secondary text); only the icon carries the metric hue,
/// so the value is the first thing the eye lands on.
private struct MetricCard<Content: View>: View {
    let title: String
    let systemImage: String
    let tint: Color
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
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
        .padding(ArgusTheme.Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .argusContentCard()
        .accessibilityElement(children: .combine)
    }
}

/// Large live number with an optional smaller trailing detail (`9.4` + `/ 16.0 GB`).
/// Value text is always `.primary` with tabular digits — never tinted by the metric hue.
private struct MetricValue: View {
    let value: String
    let detail: String?

    init(_ value: String, detail: String? = nil) {
        self.value = value
        self.detail = detail
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ArgusTheme.Space.xs) {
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

/// One direction of the network card. Both directions share the network hue; the arrow
/// glyph carries the direction (solid vs dashed is for chart series, not icons).
private struct NetworkRateLine: View {
    let systemImage: String
    let label: String
    let rate: Int

    var body: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            Image(systemName: systemImage)
                .font(.footnote.weight(.bold))
                .foregroundStyle(ArgusTheme.network)
                .frame(width: ArgusTheme.Space.lg)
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

// MARK: - History sparklines

private struct HistoryCard: View {
    let cpu: [HostSession.Sample]
    let memory: [HostSession.Sample]

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
            Sparkline(title: "CPU", samples: cpu, tint: ArgusTheme.cpu)
            Divider()
            Sparkline(title: "Memory", samples: memory, tint: ArgusTheme.memory)
        }
        .padding(ArgusTheme.Space.lg)
        .argusContentCard()
    }
}

/// Rolling line of the last `HostSession.historyCapacity` samples on a fixed 0–100 % scale.
/// New samples enter from the right so the line scrolls rather than rescaling. Plain
/// `LineMark` only — no area fills or gradients (TASTE.md §2).
private struct Sparkline: View {
    let title: String
    let samples: [HostSession.Sample]
    let tint: Color

    private var xDomain: ClosedRange<Int> {
        let latest = samples.last?.id ?? HostSession.historyCapacity
        return (latest - HostSession.historyCapacity + 1)...latest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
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
            .frame(height: ArgusTheme.Space.xxxl)
            .accessibilityLabel("\(title) usage, last \(samples.count) samples")
        }
    }
}

// MARK: - Ports

private struct PortRow: View {
    let entry: PortEntry
    let canStop: Bool
    let isStopping: Bool
    /// Whether this row is showing its inline stop confirmation.
    let isConfirming: Bool
    let onStopRequested: () -> Void
    let onStopConfirmed: () -> Void
    let onStopCancelled: () -> Void

    var body: some View {
        if isConfirming {
            inlineConfirmation
        } else {
            content
        }
    }

    /// Default row: process name, then port / PID / transport / project as meta. Ports and
    /// PIDs are monospaced; the project is a neutral hairline tag.
    private var content: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text(entry.processName)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: ArgusTheme.Space.sm) {
                    Text(verbatim: ":\(entry.port)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(verbatim: "PID \(entry.pid)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(entry.transport.rawValue)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let project = entry.project, !project.isEmpty {
                        ArgusNeutralTag(project)
                    }
                }
            }
            Spacer(minLength: 0)
            stopControl
        }
        .padding(.horizontal, ArgusTheme.Space.lg)
        .padding(.vertical, ArgusTheme.Space.sm)
        .frame(minHeight: ArgusTheme.minimumHitTarget)
    }

    /// Inline confirmation (destructive actions confirm inline and name the target) —
    /// replaces the old modal confirmation dialog for single-process stops.
    private var inlineConfirmation: some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            Text("Stop \(entry.processName) (pid \(entry.pid))?")
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Stop", action: onStopConfirmed)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ArgusTheme.bad)
                .padding(.horizontal, ArgusTheme.Space.sm)
                .frame(minHeight: ArgusTheme.minimumHitTarget)
                .contentShape(.rect)
            Button("Cancel", action: onStopCancelled)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, ArgusTheme.Space.sm)
                .frame(minHeight: ArgusTheme.minimumHitTarget)
                .contentShape(.rect)
        }
        .padding(.horizontal, ArgusTheme.Space.lg)
        .padding(.vertical, ArgusTheme.Space.sm)
        .frame(minHeight: ArgusTheme.minimumHitTarget)
    }

    @ViewBuilder
    private var stopControl: some View {
        if canStop {
            if isStopping {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: ArgusTheme.minimumHitTarget, height: ArgusTheme.minimumHitTarget)
                    .accessibilityLabel("Stopping \(entry.processName)")
            } else {
                Button("Stop", action: onStopRequested)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ArgusTheme.bad)
                    .padding(.horizontal, ArgusTheme.Space.sm)
                    .frame(
                        minWidth: ArgusTheme.minimumHitTarget,
                        minHeight: ArgusTheme.minimumHitTarget
                    )
                    .contentShape(.rect)
                    .accessibilityLabel("Stop \(entry.processName)")
            }
        }
    }
}
