import Foundation

/// How a tailnet peer is currently reachable. Raw values are cross-platform
/// wire strings; "self" marks this machine's own node.
public enum TailnetConnectionPath: String, Sendable, Equatable, Codable {
    /// Direct LAN/mesh path (`CurAddr` is populated).
    case direct
    /// Relayed through a DERP region.
    case derp
    /// Not connected.
    case offline
    /// This machine's own node (never mixed with the other cases).
    case selfNode = "self"
}

/// One tailnet peer, mapped from a `tailscale status --json` Peer entry
/// (Milestone 10, ARCHITECTURE.md §10). Identity is the node public key that
/// keys the status `Peer` map — stable across restarts and CLI versions.
public struct TailnetPeer: Identifiable, Sendable, Equatable, Codable {
    /// Node public key from the status `Peer` map (stable identity).
    public let id: String
    public let hostName: String
    /// MagicDNS name with the trailing dot trimmed ("studio.tail1234.ts.net").
    public let dnsName: String
    /// "macOS", "linux", "Windows", "iOS", …
    public let os: String
    /// Tailscale IPs of the peer (IPv4 first when present).
    public let tailscaleIPs: [String]
    public let isOnline: Bool
    /// True for the snapshot's `selfNode` entry.
    public let isSelf: Bool
    /// Currently the selected exit node.
    public let isExitNode: Bool
    /// Usable as an exit node.
    public let isExitNodeOption: Bool
    public let path: TailnetConnectionPath
    /// DERP region when the peer relays (e.g. "fra"); nil when direct.
    public let relayRegion: String?
    /// Filled by `tailscale ping`, never by status parsing.
    public let latencyMs: Double?
    /// Node key expiry; nil for Tailscale's zero value ("0001-01-01T00:00:00Z").
    public let keyExpiry: Date?
    /// A paired Argus host: any of the peer's IPs is in the paired set.
    public let hasArgus: Bool

    public init(
        id: String,
        hostName: String,
        dnsName: String,
        os: String,
        tailscaleIPs: [String],
        isOnline: Bool,
        isSelf: Bool,
        isExitNode: Bool,
        isExitNodeOption: Bool,
        path: TailnetConnectionPath,
        relayRegion: String?,
        latencyMs: Double?,
        keyExpiry: Date?,
        hasArgus: Bool
    ) {
        self.id = id
        self.hostName = hostName
        self.dnsName = dnsName
        self.os = os
        self.tailscaleIPs = tailscaleIPs
        self.isOnline = isOnline
        self.isSelf = isSelf
        self.isExitNode = isExitNode
        self.isExitNodeOption = isExitNodeOption
        self.path = path
        self.relayRegion = relayRegion
        self.latencyMs = latencyMs
        self.keyExpiry = keyExpiry
        self.hasArgus = hasArgus
    }
}

/// One point-in-time reading of the tailnet (Milestone 10): peers, connection
/// paths, and the derived counts for the Fleet strip.
public struct TailnetSnapshot: Sendable, Equatable, Codable {
    public let timestamp: Date
    /// Tailscale backend state, e.g. "Running", "NeedsLogin", "Stopped".
    public let backendState: String
    /// Tailnet name (`CurrentTailnet.Name`, falling back to the MagicDNS
    /// suffix); nil when the status payload carries neither.
    public let tailnetName: String?
    /// This machine's own node, if the payload reported it.
    public let selfNode: TailnetPeer?
    public let peers: [TailnetPeer]
    /// Counts over `peers` (the self node is never counted).
    public let onlineCount: Int
    public let directCount: Int
    public let derpCount: Int

    public init(
        timestamp: Date,
        backendState: String,
        tailnetName: String?,
        selfNode: TailnetPeer?,
        peers: [TailnetPeer],
        onlineCount: Int,
        directCount: Int,
        derpCount: Int
    ) {
        self.timestamp = timestamp
        self.backendState = backendState
        self.tailnetName = tailnetName
        self.selfNode = selfNode
        self.peers = peers
        self.onlineCount = onlineCount
        self.directCount = directCount
        self.derpCount = derpCount
    }
}
