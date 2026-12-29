import Foundation

// MARK: - VM models (Milestone 10)
//
// Shared between macOS and iOS (ArgusShared): plain Codable value types with
// zero AppKit imports. `VMsSnapshot` is the wire shape the VMs panel and the
// optional sync payload use. Remote `stop` is a `.destructive` action and is
// always blocked for the `vms` module by `RemoteActionPolicy`.

/// A local VM provider whose CLI Argus can read.
public enum VMProviderKind: String, Sendable, Equatable, Codable, CaseIterable {
    case utm = "UTM"
    case parallels = "Parallels"
    case lima = "Lima"
    case colima = "Colima"
    case multipass = "Multipass"
    case wsl2 = "WSL2"
    case proxmox = "Proxmox"
}

/// Coarse VM lifecycle state. Provider-specific words (e.g. virsh's
/// "shut off") are mapped onto these by the parsers; anything unrecognized
/// is `.unknown` — never guessed.
public enum VMState: String, Sendable, Equatable, Codable {
    case running
    case stopped
    case paused
    case suspended
    case unknown
}

/// One VM as reported by its provider's CLI.
public struct VMSummary: Identifiable, Sendable, Equatable, Codable {
    /// Provider-native identity: the UUID for UTM/Parallels, the name for
    /// Lima/Colima/Multipass (those CLIs take the name as the target argument).
    public let id: String
    public let name: String
    public let provider: VMProviderKind
    public let state: VMState
    public let cpus: Int?
    public let memoryBytes: UInt64?
    public let diskBytes: UInt64?
    /// First IPv4 address the provider reports, when any.
    public let address: String?

    public init(
        id: String,
        name: String,
        provider: VMProviderKind,
        state: VMState,
        cpus: Int?,
        memoryBytes: UInt64?,
        diskBytes: UInt64?,
        address: String?
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.state = state
        self.cpus = cpus
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.address = address
    }
}

/// A point-in-time inventory of every local VM Argus can see.
public struct VMsSnapshot: Sendable, Equatable, Codable {
    public let timestamp: Date
    /// All VMs across providers, in provider order then CLI order.
    public let vms: [VMSummary]
    public let runningCount: Int
    public let stoppedCount: Int
    /// Providers whose CLI resolved on this machine (installed), whether or
    /// not the list command succeeded.
    public let availableProviders: [VMProviderKind]

    public init(
        timestamp: Date,
        vms: [VMSummary],
        runningCount: Int,
        stoppedCount: Int,
        availableProviders: [VMProviderKind]
    ) {
        self.timestamp = timestamp
        self.vms = vms
        self.runningCount = runningCount
        self.stoppedCount = stoppedCount
        self.availableProviders = availableProviders
    }
}
