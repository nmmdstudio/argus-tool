import Foundation

// Workstation health models shared across Argus targets (macOS 14+, iOS 17+).
// Foundation-only: no AppKit, no platform types beyond Date/String/Int/Double/Bool.
//
// Every model is Sendable + Equatable + Codable so snapshots cross module
// boundaries and persist offline-first without conversion layers. `id` is a
// stored property with a derived default (`name`, `path`, provider, …), so
// plain synthesized Codable round-trips losslessly.

/// Version of one development toolchain on this machine.
/// `path` is the resolved executable path when the collector could obtain it.
public struct ToolchainVersion: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let name: String
    public let version: String
    public let path: String?

    public init(
        id: String? = nil,
        name: String,
        version: String,
        path: String? = nil
    ) {
        self.name = name
        self.version = version
        self.path = path
        self.id = id ?? name
    }
}

/// A tool whose version differs between this machine and a paired host.
public struct ToolchainDriftItem: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let tool: String
    public let localVersion: String
    public let remoteVersion: String
    public let remoteHost: String

    public init(
        id: String? = nil,
        tool: String,
        localVersion: String,
        remoteVersion: String,
        remoteHost: String
    ) {
        self.tool = tool
        self.localVersion = localVersion
        self.remoteVersion = remoteVersion
        self.remoteHost = remoteHost
        self.id = id ?? "\(remoteHost)/\(tool)"
    }
}

/// Status of one git repository the user listed for workstation monitoring.
/// `uncommittedCount` covers modified/staged entries and untracked files;
/// `unpushedCount` is the ahead count from `# branch.ab`.
public struct RepoStatusSummary: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let name: String
    public let path: String
    public let branch: String?
    public let uncommittedCount: Int
    public let unpushedCount: Int

    public init(
        id: String? = nil,
        name: String,
        path: String,
        branch: String?,
        uncommittedCount: Int,
        unpushedCount: Int
    ) {
        self.name = name
        self.path = path
        self.branch = branch
        self.uncommittedCount = uncommittedCount
        self.unpushedCount = unpushedCount
        self.id = id ?? path
    }
}

/// Expiry of one developer credential: signing certificate, provisioning
/// profile, or local mkcert CA.
public struct CertExpiryItem: Sendable, Equatable, Codable, Identifiable {
    public enum Kind: String, Sendable, Equatable, Codable {
        case certificate
        case provisioningProfile
        case mkcertCA
    }

    public let id: String
    public let name: String
    public let kind: Kind
    public let expiresAt: Date
    public let daysRemaining: Int

    public init(
        id: String? = nil,
        name: String,
        kind: Kind,
        expiresAt: Date,
        daysRemaining: Int
    ) {
        self.name = name
        self.kind = kind
        self.expiresAt = expiresAt
        self.daysRemaining = daysRemaining
        self.id = id ?? name
    }
}

/// Backup freshness for one provider. Nil `lastBackupAt`/`ageDays` with a
/// factual `detail` means the provider reported nothing usable.
public struct BackupStatus: Sendable, Equatable, Codable, Identifiable {
    public enum Provider: String, Sendable, Equatable, Codable {
        case timeMachine
        case restic
    }

    public let id: String
    public let provider: Provider
    public let lastBackupAt: Date?
    public let ageDays: Double?
    public let detail: String

    public init(
        id: String? = nil,
        provider: Provider,
        lastBackupAt: Date?,
        ageDays: Double?,
        detail: String
    ) {
        self.provider = provider
        self.lastBackupAt = lastBackupAt
        self.ageDays = ageDays
        self.detail = detail
        self.id = id ?? provider.rawValue
    }
}

/// One build duration entry written by the opt-in shell build hook (JSONL).
public struct BuildTimingRecord: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let project: String
    public let command: String
    public let durationSeconds: Double
    public let succeeded: Bool
    public let timestamp: Date

    public init(
        id: String? = nil,
        project: String,
        command: String,
        durationSeconds: Double,
        succeeded: Bool,
        timestamp: Date
    ) {
        self.project = project
        self.command = command
        self.durationSeconds = durationSeconds
        self.succeeded = succeeded
        self.timestamp = timestamp
        self.id = id ?? "\(project)/\(command)"
    }
}

/// Full workstation-health payload produced by a single sampling pass.
public struct WorkstationSnapshot: Sendable, Equatable, Codable {
    public let timestamp: Date
    public let toolchains: [ToolchainVersion]
    public let drift: [ToolchainDriftItem]
    public let repos: [RepoStatusSummary]
    public let certs: [CertExpiryItem]
    public let backups: [BackupStatus]
    public let buildTimings: [BuildTimingRecord]
    public let status: String
    public let summary: String

    public init(
        timestamp: Date,
        toolchains: [ToolchainVersion],
        drift: [ToolchainDriftItem],
        repos: [RepoStatusSummary],
        certs: [CertExpiryItem],
        backups: [BackupStatus],
        buildTimings: [BuildTimingRecord],
        status: String,
        summary: String
    ) {
        self.timestamp = timestamp
        self.toolchains = toolchains
        self.drift = drift
        self.repos = repos
        self.certs = certs
        self.backups = backups
        self.buildTimings = buildTimings
        self.status = status
        self.summary = summary
    }
}
