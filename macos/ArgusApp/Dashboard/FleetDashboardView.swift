import AppKit
import ArgusCore
import Charts
import SwiftUI

/// Multi-device Fleet Overview viewer inside the macOS Dashboard (`sync-v1` Tier 1 LAN & Tailscale).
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
        .navigationTitle("Fleet")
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

    private var fleetListPane: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                .argusGlassButtonStyle(prominent: true)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !hostStore.hosts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("PAIRED")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            ForEach(hostStore.hosts) { host in
                                let isSelected = selectedHost?.id == host.id
                                ArgusContentCard(padding: 10) {
                                    HStack(spacing: 8) {
                                        Image(systemName: "desktopcomputer")
                                            .foregroundStyle(isSelected ? ArgusPalette.cpu : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(host.name)
                                                .font(.callout.weight(.semibold))
                                                .lineLimit(1)
                                            Text("\(host.hosts.first ?? "—"):\(host.port)")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Text(host.permission.rawValue.uppercased())
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(
                                                (host.permission == .rw ? Color.orange : Color.secondary).opacity(0.18),
                                                in: Capsule()
                                            )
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
                                }
                                .overlay {
                                    if isSelected {
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(ArgusPalette.cpu.opacity(0.75), lineWidth: 1.5)
                                    }
                                }
                                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .onTapGesture {
                                    selectedHostID = host.id
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("DISCOVERED ON LAN")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)

                        if discoveredHosts.isEmpty {
                            Text("Searching for `_argus._tcp` hosts…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        } else {
                            ForEach(discoveredHosts) { found in
                                ArgusContentCard(padding: 10) {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(found.name)
                                                .font(.callout.weight(.medium))
                                                .lineLimit(1)
                                            Text([found.platform, found.fingerprintPrefix.map { "fp \($0)…" }].compactMap { $0 }.joined(separator: " · "))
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
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .argusSoftScrollEdge()
        }
    }
}

private struct RemoteHostDetailPane: View {
    let host: PairedHost
    let token: String?

    @State private var connectionState: SyncConnectionState = .disconnected
    @State private var negotiatedPermission: SyncPermission
    @State private var latestSnapshot: SystemSnapshot?
    @State private var history: [SystemSnapshot] = []
    @State private var ports: [PortEntry] = []
    @State private var statusNote: String?
    @State private var pendingStop: PortEntry?
    @State private var activeClient: SyncClient?
    @State private var reconnectToken = UUID()

    init(host: PairedHost, token: String?) {
        self.host = host
        self.token = token
        self._negotiatedPermission = State(initialValue: host.permission)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerPills

                if let statusNote {
                    Text(statusNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let snap = latestSnapshot {
                    let recent = Array(history.suffix(60))
                    HStack(spacing: 12) {
                        RemoteMetricTile(
                            title: "CPU",
                            value: String(format: "%.1f%%", snap.cpu.usagePercent),
                            subtitle: "Remote host",
                            tint: ArgusPalette.cpu
                        )
                        RemoteMetricTile(
                            title: "Memory",
                            value: TelemetryFormat.gigabytes(snap.memory.usedBytes),
                            subtitle: "of \(TelemetryFormat.gigabytes(snap.memory.totalBytes)) · \(snap.memory.pressure.rawValue)",
                            tint: ArgusPalette.memoryPressure(snap.memory.pressure)
                        )
                        RemoteMetricTile(
                            title: "Network",
                            value: "↓ \(TelemetryFormat.bytesPerSecond(snap.network.bytesPerSecondIn))",
                            subtitle: "↑ \(TelemetryFormat.bytesPerSecond(snap.network.bytesPerSecondOut))",
                            tint: ArgusPalette.netDownload
                        )
                        RemoteMetricTile(
                            title: "Thermal",
                            value: snap.thermal.map { String(format: "%.1f °C", $0.celsius) } ?? "—",
                            subtitle: snap.gpu.map { String(format: "GPU %.0f%%", $0.usagePercent) } ?? "GPU —",
                            tint: ArgusPalette.thermal
                        )
                    }

                    ArgusContentCard(padding: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("CPU & Memory (%)")
                                .font(.headline)
                            Chart {
                                ForEach(Array(recent.enumerated()), id: \.offset) { idx, item in
                                    LineMark(
                                        x: .value("T", idx),
                                        y: .value("CPU", item.cpu.usagePercent),
                                        series: .value("Metric", "CPU")
                                    )
                                    .foregroundStyle(ArgusPalette.cpu)
                                    LineMark(
                                        x: .value("T", idx),
                                        y: .value("Memory", TelemetryFormat.memoryPercent(item.memory)),
                                        series: .value("Metric", "Memory")
                                    )
                                    .foregroundStyle(ArgusPalette.memoryWarning)
                                }
                            }
                            .chartYScale(domain: 0...100)
                            .chartXAxis(.hidden)
                            .chartLegend(position: .top)
                            .frame(height: 180)
                        }
                    }
                } else {
                    ArgusContentCard(padding: 36) {
                        ContentUnavailableView(
                            connectionTitle,
                            systemImage: "antenna.radiowaves.left.and.right",
                            description: Text(connectionSubtitle)
                        )
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Listening Ports (\(ports.count))")
                        .font(.headline)

                    if ports.isEmpty {
                        Text("No listening sockets reported.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVStack(spacing: 6) {
                            ForEach(ports) { entry in
                                ArgusContentCard(padding: 10) {
                                    HStack {
                                        Text(":\(entry.port)")
                                            .font(.callout.monospacedDigit().weight(.semibold))
                                            .frame(width: 64, alignment: .leading)
                                        Text(entry.transport.rawValue.uppercased())
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(.quaternary, in: Capsule())
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(entry.project ?? entry.processName)
                                                .font(.callout.weight(.medium))
                                            Text("\(entry.processName) · PID \(entry.pid)")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if negotiatedPermission == .rw {
                                            Button("Stop", role: .destructive) {
                                                pendingStop = entry
                                            }
                                            .controlSize(.small)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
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
        .alert(
            "Stop Remote Process?",
            isPresented: Binding(
                get: { pendingStop != nil },
                set: { if !$0 { pendingStop = nil } }
            ),
            presenting: pendingStop
        ) { entry in
            Button("Stop \(entry.processName)", role: .destructive) {
                guard let client = activeClient else { return }
                Task {
                    try? await client.sendStopRequest(pid: entry.pid, port: entry.port)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("Send a stop request for \(entry.processName) (PID \(entry.pid), port \(entry.port)) on \(host.name)?")
        }
    }

    private var headerPills: some View {
        ArgusGlassContainer(spacing: 8) {
            HStack(spacing: 8) {
                Text(host.name)
                    .font(.title2.weight(.semibold))

                switch connectionState {
                case let .connected(activeHost):
                    let isTS = NetworkAddressDetector.isTailscaleIPv4(activeHost)
                    Label("Connected · \(activeHost)", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .argusGlassSurface(in: Capsule(), tint: .green)
                    Text(isTS ? "Tailscale" : "LAN")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .argusGlassSurface(in: Capsule(), tint: isTS ? ArgusPalette.routeTailscale : ArgusPalette.routeLAN)
                case let .connecting(candidate):
                    Label("Connecting \(candidate)…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .argusGlassSurface(in: Capsule())
                case let .failed(message):
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .argusGlassSurface(in: Capsule(), tint: .red)
                case .disconnected:
                    Text("Disconnected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .argusGlassSurface(in: Capsule())
                }

                Text(negotiatedPermission.rawValue.uppercased())
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .argusGlassSurface(in: Capsule(), tint: negotiatedPermission == .rw ? .orange : nil)

                Spacer()

                Button("Reconnect") {
                    reconnectToken = UUID()
                }
                .argusGlassButtonStyle(prominent: false)
                .controlSize(.small)
            }
        }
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
        if case let .failed(msg) = connectionState {
            return msg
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
                statusNote = ok ? "Stopped PID \(pid)." : "Stop rejected for PID \(pid): \(reason ?? "denied")"
            case let .error(code, message):
                statusNote = "[\(code)] \(message)"
            }
        }
    }
}

private struct RemoteMetricTile: View {
    let title: String
    let value: String
    let subtitle: String
    let tint: Color

    var body: some View {
        ArgusContentCard(padding: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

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
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair Remote Host")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("Paste Pairing JSON")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                TextEditor(text: $pastedJSON)
                    .font(.caption.monospaced())
                    .frame(height: 80)
                    .overlay {
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(.separator, lineWidth: 0.5)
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
                .argusGlassButtonStyle(prominent: true)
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
                    .foregroundStyle(.red)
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
                    let trimmedTok = token.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedHost.isEmpty, !trimmedFP.isEmpty, !trimmedTok.isEmpty else {
                        errorMessage = "Host IP, fingerprint, and token are required."
                        return
                    }
                    let payload = PairingPayload(
                        hosts: [trimmedHost],
                        port: port,
                        fp: trimmedFP,
                        tok: trimmedTok,
                        perm: permission,
                        name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    onPair(payload)
                    dismiss()
                }
                .argusGlassButtonStyle(prominent: false)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
