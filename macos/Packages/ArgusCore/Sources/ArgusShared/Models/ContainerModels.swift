import Foundation

// Milestone 10 — `containers` module models (ADR-0007, `ARCHITECTURE.md` §10).
//
// Shared shape for the Containers & VMs section on macOS and iOS: which
// container runtime answered, which containers exist, their states, images
// and port mappings. Everything is a value type — snapshots are copied,
// cached, and encoded to sync frames without aliasing. Zero AppKit/AppUI
// imports; Foundation only.

/// One container runtime Argus talks to over its Engine API unix socket.
/// Raw values are cross-platform wire strings.
public enum ContainerRuntimeKind: String, Sendable, Equatable, Codable, CaseIterable {
    case docker = "Docker"
    case orbStack = "OrbStack"
    case podman = "Podman"
}

/// Engine API container state. Docker's wire strings are used verbatim;
/// anything unmapped (e.g. "removing") lands on `unknown`.
public enum ContainerState: String, Sendable, Equatable, Codable {
    case running
    case paused
    case exited
    case created
    case restarting
    case dead
    case unknown
}

/// One published container port (Engine API `Ports[]` entry).
public struct ContainerPortMapping: Sendable, Equatable, Codable {
    /// Public/host side; nil when the port is not published.
    public let hostPort: UInt16?
    /// Container-side port.
    public let containerPort: UInt16
    /// Transport, e.g. "tcp" / "udp".
    public let transport: String

    public init(hostPort: UInt16?, containerPort: UInt16, transport: String) {
        self.hostPort = hostPort
        self.containerPort = containerPort
        self.transport = transport
    }
}

/// One container, as listed by the Engine API (`/containers/json?all=1`).
/// `cpuPercent`/`memoryBytes` stay nil until the stats enrichment pass.
public struct ContainerSummary: Identifiable, Sendable, Equatable, Codable {
    /// 12-char short ID — what `docker ps` prints.
    public let id: String
    public let fullID: String
    /// Container name with the Engine API's leading `/` stripped.
    public let name: String
    public let image: String
    public let runtime: ContainerRuntimeKind
    public let state: ContainerState
    /// Human status text, e.g. "Up 2 hours" — shown as-is.
    public let statusText: String
    public let ports: [ContainerPortMapping]
    public let createdAt: Date?
    public let cpuPercent: Double?
    public let memoryBytes: UInt64?

    public init(
        id: String,
        fullID: String,
        name: String,
        image: String,
        runtime: ContainerRuntimeKind,
        state: ContainerState,
        statusText: String,
        ports: [ContainerPortMapping],
        createdAt: Date?,
        cpuPercent: Double?,
        memoryBytes: UInt64?
    ) {
        self.id = id
        self.fullID = fullID
        self.name = name
        self.image = image
        self.runtime = runtime
        self.state = state
        self.statusText = statusText
        self.ports = ports
        self.createdAt = createdAt
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}

/// One reading of the host's container runtime, produced by
/// `ContainersModule.sampleDetailed()`.
public struct ContainersSnapshot: Sendable, Equatable, Codable {
    public let timestamp: Date
    /// The runtime that answered first in candidate order; nil when none did.
    public let runtime: ContainerRuntimeKind?
    /// The unix socket path that answered; nil when no runtime is reachable.
    public let socketPath: String?
    public let containers: [ContainerSummary]
    /// Containers whose process exists: running, paused, or restarting —
    /// so `runningCount + stoppedCount == containers.count` always holds.
    public let runningCount: Int
    public let stoppedCount: Int

    public init(
        timestamp: Date,
        runtime: ContainerRuntimeKind?,
        socketPath: String?,
        containers: [ContainerSummary],
        runningCount: Int,
        stoppedCount: Int
    ) {
        self.timestamp = timestamp
        self.runtime = runtime
        self.socketPath = socketPath
        self.containers = containers
        self.runningCount = runningCount
        self.stoppedCount = stoppedCount
    }
}
