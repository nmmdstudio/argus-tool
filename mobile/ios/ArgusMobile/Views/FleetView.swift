import ArgusShared
import SwiftUI

/// Fleet tab root: the Macs this phone is paired with, plus Argus hosts visible on the LAN.
///
/// Native inset-grouped list on the system grouped background (SYSTEM.md v3) — no custom
/// canvas, no floating pills. The tab's `NavigationStack` lives in `ArgusMobileApp`; this
/// view pushes `HostDetailView`. Rows carry name, platform glyph, a neutral route tag, the
/// endpoint as key value, and a 6×6 status square (SYSTEM.md §3.3).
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
        List {
            pairedSection
            discoveredSection
        }
        .listStyle(.insetGrouped)
        .argusSoftScrollEdge()
        .navigationTitle("Fleet")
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
            // Toolbar items are system chrome: iOS 26+ draws this on Liquid Glass itself,
            // so it must not get a glass style of its own (that would be glass on glass).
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
                        PairedHostRow(host: host, isOnline: isDiscovered(host))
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
                HStack(spacing: ArgusTheme.Space.sm) {
                    ProgressView()
                    Text("Looking for Argus hosts…")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(discoveredHosts) { host in
                    let paired = isPaired(host)
                    Button {
                        pairingRequest = PairingRequest(discovered: host)
                    } label: {
                        DiscoveredHostRow(host: host, isPaired: paired)
                    }
                    .buttonStyle(.plain)
                    .disabled(paired)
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

    /// A paired Mac currently advertising on the LAN is genuinely reachable right now;
    /// absence only means "not seen on Bonjour", never a claim about Tailscale reachability.
    private func isDiscovered(_ host: PairedHost) -> Bool {
        discoveredHosts.contains { discovered in
            guard let prefix = discovered.fingerprintPrefix?.lowercased(), !prefix.isEmpty else {
                return false
            }
            return host.fingerprint.hasPrefix(prefix)
        }
    }
}

// MARK: - Platform glyphs

/// SF Symbol for a reported platform. Paired hosts are Macs by construction of the pairing
/// flow, so they always get the Mac glyph.
private func platformGlyph(_ platform: String?) -> String {
    switch platform?.lowercased() {
    case "ios": "iphone"
    case "android": "smartphone"
    case "linux": "server.rack"
    default: "desktopcomputer" // macOS, Windows, unknown
    }
}

// MARK: - Rows

private struct PairedHostRow: View {
    let host: PairedHost
    /// Whether the host is advertising on the LAN right now (live Bonjour fact).
    let isOnline: Bool

    var body: some View {
        HStack(spacing: ArgusTheme.Space.md) {
            Image(systemName: platformGlyph("macos"))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: ArgusTheme.Space.xxl)
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text(host.name)
                    .font(.headline)
                Text(endpointSummary)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: ArgusTheme.Space.sm)
            if let route {
                ArgusNeutralTag(route.rawValue)
            }
            ArgusStatusSquare(
                color: isOnline ? ArgusTheme.ok : Color.secondary,
                word: isOnline ? "Online" : "Paired"
            )
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .frame(minHeight: ArgusTheme.minimumHitTarget)
        .accessibilityElement(children: .combine)
    }

    private var route: NetworkRoute? {
        guard let primary = host.hosts.first else { return nil }
        return NetworkRoute(host: primary)
    }

    /// The key value a fleet row can know without connecting: the host endpoint.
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
        HStack(spacing: ArgusTheme.Space.md) {
            Image(systemName: platformGlyph(host.platform))
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: ArgusTheme.Space.xxl)
            VStack(alignment: .leading, spacing: ArgusTheme.Space.xs) {
                Text(host.name)
                    .font(.body)
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: ArgusTheme.Space.sm)
            ArgusStatusSquare(
                color: isPaired ? Color.secondary : ArgusTheme.ok,
                word: isPaired ? "Paired" : "Nearby"
            )
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .frame(minHeight: ArgusTheme.minimumHitTarget)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isPaired ? "" : "Opens pairing")
    }

    private var detail: String {
        guard let platform = host.platform, !platform.isEmpty else {
            return "Argus host"
        }
        return TelemetryFormat.platformName(platform)
    }
}
