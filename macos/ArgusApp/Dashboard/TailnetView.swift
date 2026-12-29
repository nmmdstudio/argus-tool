import ArgusCore
import SwiftUI

/// Tailnet peer list (`SYSTEM.md` §8, Milestone 10).
/// Uses the local `tailscale` CLI — no Tailscale SDK. Shows peers even without
/// Argus installed as basic devices (online, direct vs DERP, latency, key expiry).
struct TailnetView: View {
    @Bindable var runtime: AppRuntime

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: ArgusTheme.Space.lg) {
                summaryPanel
                peersPanel
            }
            .padding(ArgusTheme.Space.xl)
        }
        .argusSoftScrollEdge()
        .navigationTitle("Tailscale")
    }

    private var summaryPanel: some View {
        let snap = runtime.tailnetSnapshot
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            LazyVGrid(
                columns: Array(
                    repeating: GridItem(.flexible(), spacing: ArgusTheme.Space.lg, alignment: .top),
                    count: 3
                ),
                spacing: ArgusTheme.Space.lg
            ) {
                ArgusMetric(
                    label: "Online Peers",
                    value: snap.map { "\($0.onlineCount)" } ?? "—",
                    unit: snap.map { "of \($0.peers.count)" },
                    detail: snap?.tailnetName ?? "Tailscale CLI not detected",
                    hue: ArgusTheme.network
                )
                ArgusMetric(
                    label: "Direct Paths",
                    value: snap.map { "\($0.directCount)" } ?? "—",
                    detail: snap.map { "\($0.derpCount) via DERP" } ?? "—"
                )
                ArgusMetric(
                    label: "State",
                    value: snap?.backendState ?? "—",
                    detail: snap?.selfNode.map { $0.tailscaleIPs.first ?? $0.dnsName } ?? "No local node"
                )
            }
        }
    }

    private var peersPanel: some View {
        let peers = runtime.tailnetSnapshot?.peers ?? []
        return ArgusPanel(padding: runtime.dataDensity.panelPadding) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text("Peers")
                        .font(.subheadline.weight(.semibold))
                    Text("\(peers.count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button("Refresh") {
                        Task { await runtime.refreshTailnet() }
                    }
                    .controlSize(.small)
                }
                .padding(.bottom, ArgusTheme.Space.sm)

                if peers.isEmpty {
                    Text("No Tailscale peers found. Install and sign in to Tailscale to list your tailnet here.")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                        .padding(.vertical, ArgusTheme.Space.lg)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(Array(peers.enumerated()), id: \.element.id) { index, peer in
                        if index > 0 {
                            Divider()
                        }
                        peerRow(peer)
                    }
                }
            }
        }
    }

    private func peerRow(_ peer: TailnetPeer) -> some View {
        HStack(spacing: ArgusTheme.Space.sm) {
            ArgusStatusIndicator(state: peer.isOnline ? .ok : .unknown)
                .frame(width: 64, alignment: .leading)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: ArgusTheme.Space.xs) {
                    Text(peer.hostName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    if peer.hasArgus {
                        ArgusNeutralTag(text: "Argus")
                    }
                    if peer.isExitNode {
                        ArgusNeutralTag(text: "Exit")
                    }
                }
                Text(peer.os)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if let ip = peer.tailscaleIPs.first {
                Text(verbatim: ip)
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
            }

            ArgusNeutralTag(text: pathLabel(for: peer))

            if let latency = peer.latencyMs {
                Text(String(format: "%.1f ms", latency))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 58, alignment: .trailing)
            }

            if let expiry = peer.keyExpiry {
                Text(expiry.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Button("Copy SSH") {
                runtime.copySSHCommand(for: peer)
            }
            .controlSize(.small)

            Button("Screen") {
                runtime.openScreenSharing(for: peer)
            }
            .controlSize(.small)
            .disabled(!peer.isOnline || peer.tailscaleIPs.isEmpty)
        }
        .padding(.vertical, ArgusTheme.Space.xs)
        .frame(minHeight: runtime.dataDensity.rowHeight - ArgusTheme.Space.sm)
    }

    private func pathLabel(for peer: TailnetPeer) -> String {
        switch peer.path {
        case .direct: "Direct"
        case .derp: peer.relayRegion.map { "DERP (\($0))" } ?? "DERP"
        case .offline: "Offline"
        case .selfNode: "Self"
        }
    }
}
