import Foundation

// MARK: - Storage models (Milestone 11)
//
// Shared between macOS and iOS (ArgusShared): plain Codable value types with
// zero AppKit imports. `StorageSnapshot` is the wire shape the Storage panel
// and the optional sync payload use. The `storage` module's destructive
// action is never available remotely (`RemoteActionPolicy` blocks it for
// module id "storage", AGENTS.md product rule).

/// One mounted volume's capacity reading.
public struct VolumeStatus: Identifiable, Sendable, Equatable, Codable {
    /// Stable identity; defaults to `mountPath`.
    public var id: String
    /// Volume name as the system reports it (e.g. "Macintosh HD").
    public var name: String
    /// Absolute mount path (e.g. "/" or "/Volumes/Data").
    public var mountPath: String
    public var totalBytes: UInt64
    public var availableBytes: UInt64
    public var usedBytes: UInt64
    /// Forecast days until the volume is full, from the free-bytes history
    /// (linear regression); nil when there is not enough history or the
    /// free space is not declining.
    public var freeDaysForecast: Double?

    public init(
        id: String? = nil,
        name: String,
        mountPath: String,
        totalBytes: UInt64,
        availableBytes: UInt64,
        usedBytes: UInt64,
        freeDaysForecast: Double? = nil
    ) {
        self.id = id ?? mountPath
        self.name = name
        self.mountPath = mountPath
        self.totalBytes = totalBytes
        self.availableBytes = availableBytes
        self.usedBytes = usedBytes
        self.freeDaysForecast = freeDaysForecast
    }
}

/// One disk's SMART / NVMe health reading (helper-provided; see ADR-0002 —
/// no new privileges, the reading arrives through the existing read-only
/// helper seam).
public struct SmartHealthSummary: Identifiable, Sendable, Equatable, Codable {
    /// Stable identity; defaults to `deviceName`.
    public var id: String
    /// Device node or model name, e.g. "/dev/disk0".
    public var deviceName: String
    /// NVMe `percentage_used` (0–100+); nil when the drive does not report
    /// a wear indicator (most SATA drives).
    public var wearPercent: Double?
    public var temperatureC: Double?
    public var powerOnHours: Int?
    /// Short health word: "ok" / "fail" / "unknown" — text first, never
    /// colour-only (SYSTEM.md §4).
    public var status: String

    public init(
        id: String? = nil,
        deviceName: String,
        wearPercent: Double? = nil,
        temperatureC: Double? = nil,
        powerOnHours: Int? = nil,
        status: String
    ) {
        self.id = id ?? deviceName
        self.deviceName = deviceName
        self.wearPercent = wearPercent
        self.temperatureC = temperatureC
        self.powerOnHours = powerOnHours
        self.status = status
    }
}

/// One reclaimable developer cache the user can move to Trash.
public struct ReclaimableCacheItem: Identifiable, Sendable, Equatable, Codable {
    /// Closed set of well-known cache kinds; wire values are the camelCase
    /// case names.
    public enum Kind: String, Sendable, Equatable, Codable {
        case derivedData
        case xcodeSimulators
        case homebrew
        case gradle
        case nodeModules
        case docker
        case other
    }

    /// Stable identity; defaults to `path`.
    public var id: String
    /// Human name shown in the list, e.g. "Xcode DerivedData".
    public var name: String
    /// Absolute path of the cache directory.
    public var path: String
    public var kind: Kind
    public var sizeBytes: UInt64

    public init(
        id: String? = nil,
        name: String,
        path: String,
        kind: Kind,
        sizeBytes: UInt64
    ) {
        self.id = id ?? path
        self.name = name
        self.path = path
        self.kind = kind
        self.sizeBytes = sizeBytes
    }
}

/// A point-in-time rollup of everything the storage module knows.
public struct StorageSnapshot: Sendable, Equatable, Codable {
    public var timestamp: Date
    public var volumes: [VolumeStatus]
    public var smart: [SmartHealthSummary]
    public var caches: [ReclaimableCacheItem]
    /// Sum of every cache's `sizeBytes`.
    public var totalReclaimableBytes: UInt64
    /// Short health word: "ok" / "warn" (a volume forecast under two weeks
    /// out, or a SMART failure).
    public var status: String
    /// One-line human summary for the section header.
    public var summary: String

    public init(
        timestamp: Date,
        volumes: [VolumeStatus],
        smart: [SmartHealthSummary],
        caches: [ReclaimableCacheItem],
        totalReclaimableBytes: UInt64,
        status: String,
        summary: String
    ) {
        self.timestamp = timestamp
        self.volumes = volumes
        self.smart = smart
        self.caches = caches
        self.totalReclaimableBytes = totalReclaimableBytes
        self.status = status
        self.summary = summary
    }
}
