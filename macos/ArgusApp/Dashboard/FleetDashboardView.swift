import AppKit
import ArgusCore
import Charts
import SwiftUI

/// Multi-device Fleet Overview viewer inside the macOS Dashboard (sync-v1
/// Tier 1 LAN & Tailscale). Native split view, hairline rows, inline stop
/// confirmation for read-write pairings.
struct FleetDashboardView: View {
    @State private var hostStore = MacHostStore()
    @State private var selectedHostID: UUID?
    @State private var discoveredHosts: [DiscoveredHost] = []
    @State private var showPairSheet = false
    @State private var pairPrefillName: String = ""

    private let browser = BonjourHostBrowser()

    private var selectedHost: PairedHost? {
        hostStore.hosts.first { $0.id == selectedHostID } ?? hostStore.hosts.first
    }

    var body: some View {
        HSplitView {
            fleetListPane
                .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)

            Group {
                if let host = selectedHost {
                    RemoteHostDetailPane(
                        host: host,
                        token: hostStore.token(for: host)
                    )
                    .id(host.id)
                } else {
                    ContentUnavailableView(
                        "No Paired Hosts",
                        systemImage: "server.rack",
                        description: Text("Pair another Mac, Linux, or Windows machine using its Pairing JSON or Tailscale IP.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .navigationTitle("Devices")
        .task {
            let stream = await browser.browse()
            for await found in stream {
                guard !Task.isCancelled else { break }
                discoveredHosts = found
            }
        }
        .onDisappear {
            Task { await browser.stop() }
        }
        .sheet(isPresented: $showPairSheet) {
            MacPairHostSheet(initialName: pairPrefillName) { payload in
                let added = hostStore.addHost(from: payload, fallbackName: pairPrefillName.isEmpty ? nil : pairPrefillName)
                selectedHostID = added.id
            }
        }
    }

    // MARK: Fleet list

    private var fleetListPane: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
            HStack {
                Text("Machines")
                    .font(.headline)
                Spacer()
                Button {
                    pairPrefillName = ""
                    showPairSheet = true
                } label: {
                    Label("Pair Host", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, ArgusTheme.Space.lg)
            .padding(.top, ArgusTheme.Space.lg)

            ScrollView {
                VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
                    if !hostStore.hosts.isEmpty {
                        VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                            Text("Paired")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)

                            ForEach(hostStore.hosts) { host in
                                pairedHostRow(host)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                        Text("Discovered on LAN")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)

                        if discoveredHosts.isEmpty {
                            Text("Searching for `_argus._tcp` hosts…")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            ForEach(discoveredHosts) { found in
                                HStack(spacing: ArgusTheme.Space.sm) {
                                    Image(systemName: "desktopcomputer")
                                        .foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 0) {
                                        Text(found.name)
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                        Text(
                                            [found.platform, found.fingerprintPrefix.map { "fp \($0)…" }]
                                                .compactMap { $0 }
                                                .joined(separator: " · ")
                                        )
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Pair") {
                                        pairPrefillName = found.name
                                        showPairSheet = true
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.horizontal, ArgusTheme.Space.sm)
                                .padding(.vertical, ArgusTheme.Space.xs)
                            }
                        }
                    }
                }
                .padding(.horizontal, ArgusTheme.Space.lg)
                .padding(.bottom, ArgusTheme.Space.lg)
            }
            .argusSoftScrollEdge()
        }
    }

    private func pairedHostRow(_ host: PairedHost) -> some View {
        let isSelected = selectedHost?.id == host.id
        return HStack(spacing: ArgusTheme.Space.sm) {
            // Selected row: 2 px system-accent left edge (SYSTEM.md §4).
            Rectangle()
                .fill(isSelected ? ArgusTheme.accent : .clear)
                .frame(width: 2)
            Image(systemName: "desktopcomputer")
                .foregroundStyle(isSelected ? ArgusTheme.accent : .secondary)
            VStack(alignment: .leading, spacing: 0) {
                Text(host.name)
                    .font(.callout.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Text(verbatim: "\(host.hosts.first ?? "—"):\(host.port)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            ArgusNeutralTag(text: host.permission == .rw ? "Read-write" : "Read-only")
            Button {
                hostStore.removeHost(host)
                if selectedHostID == host.id {
                    selectedHostID = hostStore.hosts.first?.id
                }
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove \(host.name)")
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedHostID = host.id
        }
    }
}

// MARK: - Remote host detail

private struct RemoteHostDetailPane: View {
    let host: PairedHost
    let token: String?

    @State private var connectionState: SyncConnectionState = .disconnected
    @State private var negotiatedPermission: SyncPermission
    @State private var latestSnapshot: SystemSnapshot?
    @State private var history: [SystemSnapshot] = []
    @State private var ports: [PortEntry] = []
    @State private var statusNote: String?
    @State private var inlineConfirmPID: Int32?
    @State private var activeClient: SyncClient?
    @State private var reconnectToken = UUID()

    init(host: PairedHost, token: String?) {
        self.host = host
        self.token = token
        self._negotiatedPermission = State(initialValue: host.permission)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                headerRow

                if let statusNote {
                    Text(statusNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let snap = latestSnapshot {
                    metricsPanel(snap)

                    ArgusPanel(padding: ArgusTheme.Space.lg) {
                        VStack(alignment: .leading, spacing: ArgusTheme.Space.sm) {
                            Text("CPU & Memory (%)")
                                .font(.subheadline.weight(.semibold))
                            FleetLineLegend()
                            let recent = Array(history.suffix(60))
                            Chart {
                                ForEach(Array(recent.enumerated()), id: \.offset) { index, item in
                                    LineMark(
                                        x: .value("T", index),
                                        y: .value("CPU", item.cpu.usagePercent),
                                        series: .value("Metric", "CPU")
                                    )
                                    .foregroundStyle(.primary)
                                    .lineStyle(StrokeStyle(lineWidth: 1.5))

                                    LineMark(
                                        x: .value("T", index),
                                        y: .value("Memory", TelemetryFormat.memoryPercent(item.memory)),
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
                            .frame(height: 170)
                        }
                    }
                } else {
                    ArgusPanel(padding: ArgusTheme.Space.xxl) {
                        ContentUnavailableView(
                            connectionTitle,
                            systemImage: "antenna.radiowaves.left.and.right",
                            description: Text(connectionSubtitle)
                        )
                    }
                }

                portsPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .task(id: reconnectToken) {
            await connectAndStream()
        }
        .onDisappear {
            let client = activeClient
            activeClient = nil
            Task { await client?.disconnect() }
        }
    }

    private var headerRow: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            Text(host.name)
                .font(.title2.weight(.semibold))

            ArgusStatusIndicator(state: connectionStatus)

            if case let .connected(activeHost) = connectionState {
                ArgusNeutralTag(
                    text: NetworkAddressDetector.isTailscaleIPv4(activeHost) ? "Tailscale" : "LAN"
                )
            }

            ArgusNeutralTag(text: negotiatedPermission == .rw ? "Read-write" : "Read-only")

            Spacer()

            Button("Reconnect") {
                reconnectToken = UUID()
            }
            .controlSize(.small)
        }
    }

    private var connectionStatus: ArgusStatusIndicator.State {
        switch connectionState {
        case .connected: .ok
        case .connecting: .unknown
        case .failed: .down
        case .disconnected: .unknown
        }
    }

    private func metricsPanel(_ snap: SystemSnapshot) -> some View {
        let recent = Array(history.suffix(60))
        return ArgusPanel(padding: ArgusTheme.Space.lg) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 200), spacing: ArgusTheme.Space.md)],
                spacing: ArgusTheme.Space.md
            ) {
                ArgusMetric(
                    label: "CPU",
                    value: String(format: "%.1f", snap.cpu.usagePercent),
                    unit: "%",
                    detail: host.name,
                    hue: ArgusTheme.cpu,
                    series: recent.map(\.cpu.usagePercent)
                )
                ArgusMetric(
                    label: "Memory",
                    value: TelemetryFormat.gigabytes(snap.memory.usedBytes),
                    detail: "of \(TelemetryFormat.gigabytes(snap.memory.totalBytes)) · \(snap.memory.pressure.rawValue)",
                    hue: ArgusTheme.memory,
                    series: recent.map { TelemetryFormat.memoryPercent($0.memory) }
                )
                ArgusMetric(
                    label: "Network",
                    value: "↓ \(TelemetryFormat.bytesPerSecond(snap.network.bytesPerSecondIn))",
                    detail: "↑ \(TelemetryFormat.bytesPerSecond(snap.network.bytesPerSecondOut))",
                    hue: ArgusTheme.network,
                    series: recent.map { Double($0.network.bytesPerSecondIn) }
                )
                ArgusMetric(
                    label: "Thermal",
                    value: snap.thermal.map { String(format: "%.1f", $0.celsius) } ?? "—",
                    unit: "°C",
                    detail: snap.gpu.map { String(format: "GPU %.0f%%", $0.usagePercent) } ?? "GPU —",
                    hue: ArgusTheme.temperature,
                    series: recent.compactMap(\.thermal?.celsius)
                )
            }
        }
    }

    private var portsPanel: some View {
        ArgusPanel(padding: ArgusTheme.Space.lg) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Listening Ports")
                        .font(.subheadline.weight(.semibold))
                    Text("\(ports.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .padding(.bottom, ArgusTheme.Space.xs)

                if ports.isEmpty {
                    Text("No listening sockets reported.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.md)
                        .frame(maxWidth: .infinity)
                } else {
                    ForEach(ports) { entry in
                        Divider()
                        portRow(entry)
                    }
                }
            }
        }
    }

    private func portRow(_ entry: PortEntry) -> some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            Text(verbatim: ":\(entry.port)")
                .font(.callout.monospaced().weight(.medium))
                .frame(width: 64, alignment: .leading)
            ArgusNeutralTag(text: entry.transport == .tcp ? "TCP" : "UDP")
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.project ?? entry.processName)
                    .font(.callout.weight(.medium))
                Text(verbatim: "\(entry.processName) · pid \(entry.pid)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if negotiatedPermission == .rw {
                if inlineConfirmPID == entry.pid {
                    ArgusInlineConfirm(
                        name: entry.processName,
                        pid: entry.pid,
                        onStop: {
                            inlineConfirmPID = nil
                            guard let client = activeClient else { return }
                            Task {
                                try? await client.sendStopRequest(pid: entry.pid, port: entry.port)
                            }
                        },
                        onCancel: { inlineConfirmPID = nil }
                    )
                } else {
                    Button("Stop") {
                        inlineConfirmPID = entry.pid
                    }
                    .foregroundStyle(ArgusTheme.bad)
                    .buttonStyle(.plain)
                    .controlSize(.small)
                }
            }
        }
        .padding(.vertical, ArgusTheme.Space.xs)
    }

    private var connectionTitle: String {
        switch connectionState {
        case .connecting: "Connecting to \(host.name)…"
        case .failed: "Unable to Reach \(host.name)"
        case .connected: "Waiting for Telemetry…"
        case .disconnected: "Disconnected"
        }
    }

    private var connectionSubtitle: String {
        if case let .failed(message) = connectionState {
            return message
        }
        return "Streaming over pinned TLS WebSocket (port \(host.port))."
    }

    private func connectAndStream() async {
        guard let token, !token.isEmpty else {
            connectionState = .failed("Missing bearer token in Keychain — re-pair this host.")
            return
        }
        let client = SyncClient()
        activeClient = client
        let stream = await client.connect(
            hosts: host.hosts,
            port: host.port,
            fingerprint: host.fingerprint,
            token: token
        )
        for await event in stream {
            guard !Task.isCancelled else { break }
            switch event {
            case let .stateChanged(state):
                connectionState = state
            case let .hello(_, _, permission):
                negotiatedPermission = permission
            case let .snapshot(snapshot):
                latestSnapshot = snapshot
                history.append(snapshot)
                if history.count > 120 {
                    history.removeFirst(history.count - 120)
                }
            case let .ports(list):
                ports = list
            case let .stopResult(ok, pid, reason):
                statusNote = ok ? "Stopped pid \(pid)." : "Stop rejected for pid \(pid): \(reason ?? "denied")"
            case let .error(code, message):
                statusNote = "[\(code)] \(message)"
            }
        }
    }
}

/// Inline line labels for the remote CPU & Memory chart (≤ 2 series, so no
/// Charts legend — SYSTEM.md §4).
private struct FleetLineLegend: View {
    var body: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            HStack(spacing: ArgusTheme.Space.xs) {
                Rectangle().fill(.primary).frame(width: 12, height: 2)
                Text("CPU")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: ArgusTheme.Space.xs) {
                HStack(spacing: 2) {
                    Rectangle().fill(.secondary).frame(width: 3, height: 2)
                    Rectangle().fill(.secondary).frame(width: 3, height: 2)
                    Rectangle().fill(.secondary).frame(width: 3, height: 2)
                }
                Text("Memory")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Pairing sheet

private struct MacPairHostSheet: View {
    let initialName: String
    let onPair: (PairingPayload) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pastedJSON: String = ""
    @State private var name: String = ""
    @State private var hostAddress: String = ""
    @State private var portText: String = "\(SyncConstants.defaultPort)"
    @State private var fingerprint: String = ""
    @State private var token: String = ""
    @State private var permission: SyncPermission = .ro
    @State private var errorMessage: String?

    init(initialName: String, onPair: @escaping (PairingPayload) -> Void) {
        self.initialName = initialName
        self.onPair = onPair
        self._name = State(initialValue: initialName)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ArgusTheme.Space.md) {
            Text("Pair Remote Host")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text("Paste Pairing JSON")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TextEditor(text: $pastedJSON)
                    .font(.caption.monospaced())
                    .frame(height: 80)
                    .overlay {
                        RoundedRectangle(cornerRadius: ArgusTheme.Radius.md)
                            .strokeBorder(.separator, lineWidth: 1)
                    }
                Button("Decode & Pair JSON") {
                    do {
                        let payload = try PairingPayload.decode(from: pastedJSON)
                        onPair(payload)
                        dismiss()
                    } catch {
                        errorMessage = "Invalid Pairing JSON: \(error.localizedDescription)"
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(pastedJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Divider()

            Form {
                TextField("Display Name", text: $name)
                TextField("LAN or Tailscale IP", text: $hostAddress)
                TextField("Port", text: $portText)
                TextField("TLS SHA-256 Fingerprint", text: $fingerprint)
                SecureField("Bearer Token", text: $token)
                Picker("Permission", selection: $permission) {
                    Text("Read-Only").tag(SyncPermission.ro)
                    Text("Allow Remote Stop").tag(SyncPermission.rw)
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(ArgusTheme.bad)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Add Manual Host") {
                    guard let port = UInt16(portText.trimmingCharacters(in: .whitespaces)), port > 0 else {
                        errorMessage = "Enter a valid port (1–65535)."
                        return
                    }
                    let trimmedHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedFP = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedHost.isEmpty, !trimmedFP.isEmpty, !trimmedToken.isEmpty else {
                        errorMessage = "Host IP, fingerprint, and token are required."
                        return
                    }
                    let payload = PairingPayload(
                        hosts: [trimmedHost],
                        port: port,
                        fp: trimmedFP,
                        tok: trimmedToken,
                        perm: permission,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? nil
                            : name.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    onPair(payload)
                    dismiss()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(ArgusTheme.Space.lg)
        .frame(width: 480)
    }
}
