import ArgusShared
import SwiftUI

/// Root screen: the Macs this phone is paired with, plus Argus hosts visible on the LAN.
struct FleetView: View {
    let hostStore: HostStore

    /// A request to present the pairing sheet, optionally for a discovered host.
    private struct PairingRequest: Identifiable {
        let id = UUID()
        var discovered: DiscoveredHost?
    }

    @State private var browser = BonjourHostBrowser()
    @State private var discoveredHosts: [DiscoveredHost] = []
    @State private var pairingRequest: PairingRequest?

    var body: some View {
        NavigationStack {
            List {
                pairedSection
                discoveredSection
            }
            .navigationTitle("Argus")
            .navigationDestination(for: PairedHost.ID.self) { hostID in
                if let host = hostStore.hosts.first(where: { $0.id == hostID }) {
                    HostDetailView(host: host, hostStore: hostStore)
                } else {
                    ContentUnavailableView(
                        "Mac Removed",
                        systemImage: "desktopcomputer.trianglebadge.exclamationmark",
                        description: Text("This Mac is no longer paired with this device.")
                    )
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        pairingRequest = PairingRequest()
                    } label: {
                        Label("Pair a Mac", systemImage: "plus")
                    }
                }
            }
            .sheet(item: $pairingRequest) { request in
                PairHostSheet(hostStore: hostStore, discovered: request.discovered)
            }
        }
        .task {
            for await hosts in await browser.browse() {
                discoveredHosts = hosts
            }
        }
    }

    // MARK: - Paired Macs

    private var pairedSection: some View {
        Section("Paired Macs") {
            if hostStore.hosts.isEmpty {
                ContentUnavailableView {
                    Label("No Paired Macs", systemImage: "desktopcomputer")
                } description: {
                    Text("Turn on Host Mode in Argus on your Mac, then scan its pairing QR code.")
                } actions: {
                    Button("Pair a Mac") {
                        pairingRequest = PairingRequest()
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ForEach(hostStore.hosts) { host in
                    NavigationLink(value: host.id) {
                        PairedHostRow(host: host)
                    }
                }
                .onDelete { offsets in
                    for host in offsets.map({ hostStore.hosts[$0] }) {
                        hostStore.removeHost(host)
                    }
                }
            }
        }
    }

    // MARK: - Discovered on LAN

    private var discoveredSection: some View {
        Section {
            if discoveredHosts.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Argus hosts…")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(discoveredHosts) { host in
                    let isPaired = isPaired(host)
                    Button {
                        pairingRequest = PairingRequest(discovered: host)
                    } label: {
                        DiscoveredHostRow(host: host, isPaired: isPaired)
                    }
                    .buttonStyle(.plain)
                    .disabled(isPaired)
                }
            }
        } header: {
            Text("Discovered on LAN")
        } footer: {
            Text("Macs running Argus Host Mode on this network appear here. If yours is missing, check that Local Network access is allowed for Argus in Settings.")
        }
    }

    /// Bonjour advertises the first characters of the host's certificate fingerprint, which
    /// is enough to recognize a Mac that is already paired.
    private func isPaired(_ host: DiscoveredHost) -> Bool {
        guard let prefix = host.fingerprintPrefix?.lowercased(), !prefix.isEmpty else {
            return false
        }
        return hostStore.hosts.contains { $0.fingerprint.hasPrefix(prefix) }
    }
}

private struct PairedHostRow: View {
    let host: PairedHost

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name)
                    .font(.headline)
                Text(endpointSummary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            PermissionBadge(permission: host.permission)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    private var endpointSummary: String {
        guard let primary = host.hosts.first else {
            return "No address"
        }
        let endpoint = TelemetryFormat.endpoint(host: primary, port: host.port)
        let extra = host.hosts.count - 1
        return extra > 0 ? "\(endpoint)  +\(extra)" : endpoint
    }
}

private struct DiscoveredHostRow: View {
    let host: DiscoveredHost
    let isPaired: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if isPaired {
                Label("Paired", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
            } else {
                Image(systemName: "qrcode.viewfinder")
                    .foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(isPaired ? "" : "Opens pairing")
    }

    private var detail: String {
        var parts: [String] = []
        if let platform = host.platform, !platform.isEmpty {
            parts.append(TelemetryFormat.platformName(platform))
        }
        if let prefix = host.fingerprintPrefix, !prefix.isEmpty {
            parts.append("fingerprint \(prefix)…")
        }
        return parts.isEmpty ? "Argus host" : parts.joined(separator: " · ")
    }
}

/// `RO` / `RW` capsule. Read-write is tinted because it allows stopping remote processes.
struct PermissionBadge: View {
    let permission: SyncPermission

    var body: some View {
        Text(permission.badge)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(permission == .rw ? Color.orange : Color.secondary)
            .background(
                (permission == .rw ? Color.orange : Color.secondary).opacity(0.15),
                in: Capsule()
            )
            .accessibilityLabel(permission == .rw ? "Remote stop allowed" : "Read-only")
    }
}
