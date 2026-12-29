import ArgusShared
import Foundation

// Milestone 11 — the `storage` workstation module (ADR-0007,
// `ARCHITECTURE.md` §10). Volume stats via `URL.resourceValues`, SMART/NVMe
// readings parsed from helper output, and a bounded reclaimable-cache scanner.
// The only mutation this module ever performs is **Move to Trash** — never a
// permanent delete — and only inside caller-declared allowed roots.

/// Appends path components one at a time; a component containing "/" would be
/// percent-encoded by `URL.appendingPathComponent`.
private func appendingComponents(_ components: [String], to base: URL) -> URL {
    components.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }
}

/// Errors the storage module surfaces to the Storage section and its actions.
public enum StorageError: Error, Sendable, Equatable {
    /// The canonicalized target does not exist on disk.
    case targetMissing(String)
    /// The target is one of the allowed roots itself — roots are containers,
    /// never cleanable items.
    case targetIsAllowedRoot(String)
    /// The target is not strictly inside any allowed root (traversal or
    /// symlink escape included).
    case outsideAllowedRoots(String)
}

// MARK: - Provider seam

/// Read-only storage facts. Injectable so tests run against pinned fixtures
/// instead of the host's real volumes (ADR-0006 injectable-fixture discipline).
public protocol StorageProvider: Sendable {
    func volumes() async -> [VolumeStatus]
    func smartReadings() async -> [SmartHealthSummary]
    func scanCaches() async -> [ReclaimableCacheItem]
}

/// The default provider: mounted-volume stats via `URL.resourceValues` and a
/// bounded scanner over the well-known developer caches plus user-listed
/// `node_modules` directories. SMART readings stay empty here — they need the
/// privileged read-only helper (ADR-0002, no new privileges); inject a
/// provider that parses the helper's `smartctl --json` output with
/// ``StorageModule/parseSmartctlJSON(_:)`` to populate them.
public struct SystemStorageProvider: StorageProvider {
    public let homeDirectory: URL
    /// User-listed `node_modules` directories included in the cache scan.
    public let nodeModulesDirectories: [URL]
    /// Traversal bound applied to every cache directory.
    public let maxEntriesPerCache: Int

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        nodeModulesDirectories: [URL] = [],
        maxEntriesPerCache: Int = 50_000
    ) {
        self.homeDirectory = homeDirectory
        self.nodeModulesDirectories = nodeModulesDirectories
        self.maxEntriesPerCache = maxEntriesPerCache
    }

    public func volumes() async -> [VolumeStatus] {
        let keys: [URLResourceKey] = [
            .volumeLocalizedNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  let total = values.volumeTotalCapacity,
                  total > 0
            else { return nil }
            let available = max(0, values.volumeAvailableCapacity ?? 0)
            let used = total >= available ? total - available : 0
            return VolumeStatus(
                name: values.volumeLocalizedName ?? url.lastPathComponent,
                mountPath: url.path,
                totalBytes: UInt64(total),
                availableBytes: UInt64(available),
                usedBytes: UInt64(used)
            )
        }.sorted { $0.mountPath < $1.mountPath }
    }

    public func smartReadings() async -> [SmartHealthSummary] {
        []
    }

    public func scanCaches() async -> [ReclaimableCacheItem] {
        let home = homeDirectory
        var candidates: [(name: String, url: URL, kind: ReclaimableCacheItem.Kind)] = [
            ("Xcode DerivedData", appendingComponents(["Library", "Developer", "Xcode", "DerivedData"], to: home), .derivedData),
            ("CoreSimulator Caches", appendingComponents(["Library", "Developer", "CoreSimulator", "Caches"], to: home), .xcodeSimulators),
            ("Homebrew Cache", appendingComponents(["Library", "Caches", "Homebrew"], to: home), .homebrew),
            ("Gradle Cache", appendingComponents([".gradle", "caches"], to: home), .gradle),
        ]
        for directory in nodeModulesDirectories {
            let project = directory.deletingLastPathComponent().lastPathComponent
            candidates.append(("\(project)/node_modules", directory, .nodeModules))
        }
        let manager = FileManager.default
        return candidates.compactMap { candidate in
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: candidate.url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else { return nil }
            let size = StorageModule.directorySizeBytes(
                at: candidate.url,
                maxEntries: maxEntriesPerCache,
                fileManager: manager
            )
            guard size > 0 else { return nil }
            return ReclaimableCacheItem(
                name: candidate.name,
                path: candidate.url.path,
                kind: candidate.kind,
                sizeBytes: size
            )
        }
    }
}

// MARK: - Trash seam

/// The only mutation seam: move an item to the Trash. Implementations must
/// never permanently delete — no `removeItem`, no `rm`, no unlink.
public protocol CacheTrasher: Sendable {
    /// Moves the item at `url` to the Trash and returns its new location.
    func trashItem(at url: URL) throws -> URL
}

/// The default trasher: Foundation's Trash (the user can put the item back).
public struct SystemCacheTrasher: CacheTrasher {
    public init() {}

    public func trashItem(at url: URL) throws -> URL {
        var resultingItemURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resultingItemURL)
        return resultingItemURL?.filePathURL ?? url
    }
}

// MARK: - Module

/// The `storage` workstation module. A final class because it carries one
/// piece of mutable state — the per-volume free-bytes history the forecast is
/// regressed over — guarded by `NSLock.withLock` (never held across an
/// `await`; all shared access happens inside the synchronous closure).
public final class StorageModule: WorkstationModule, @unchecked Sendable {
    public let id = "storage"
    public let displayName = "Storage"
    public let sampleInterval: Duration = .seconds(1800)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "reveal", title: "Reveal in Finder", risk: .read, targetRequired: true),
        ModuleActionDescriptor(id: "clean-cache", title: "Move to Trash", risk: .destructive, targetRequired: true),
    ]

    /// Cap per-volume history so a long-running agent stays bounded.
    private static let maxHistorySamples = 64
    /// Forecasts under this many days flip the snapshot status to "warn"
    /// (ROADMAP Milestone 12: "disk full in ~9 days" forecast alerts).
    private static let warnForecastDays = 14.0

    private let provider: any StorageProvider
    private let lock = NSLock()
    private var freeBytesHistory: [String: [(Date, UInt64)]] = [:]

    public init(provider: any StorageProvider = SystemStorageProvider()) {
        self.provider = provider
    }

    // MARK: - WorkstationModule contract

    /// Volume stats are readable in the agent's own user context — no
    /// privileges and no optional dependency gate this module.
    public func availability() async -> ModuleAvailability {
        .available
    }

    /// One `ModuleSnapshot` for the collector bus / sync frames:
    /// `reclaimableBytes` always, `minVolumeAvailableBytes` when any volume
    /// was read, `soonestFullDays` when any volume has a forecast.
    public func sample() async throws -> ModuleSnapshot {
        let snapshot = await sampleStorage()
        var metrics: [String: ModuleMetricValue] = [
            "reclaimableBytes": .number(Double(snapshot.totalReclaimableBytes)),
        ]
        if let minAvailable = snapshot.volumes.map(\.availableBytes).min() {
            metrics["minVolumeAvailableBytes"] = .number(Double(minAvailable))
        }
        if let soonest = snapshot.volumes.compactMap(\.freeDaysForecast).min() {
            metrics["soonestFullDays"] = .number(soonest)
        }
        return ModuleSnapshot(
            moduleID: id,
            timestamp: snapshot.timestamp,
            status: snapshot.status,
            summary: snapshot.summary,
            metrics: metrics
        )
    }

    // MARK: - Sampling

    /// The full storage reading. Each call appends one free-bytes sample per
    /// volume to the locked history and regresses the forecast over it, so the
    /// first call after launch carries no forecast (a single sample cannot
    /// establish a trend).
    public func sampleStorage(now: Date = .now) async -> StorageSnapshot {
        let volumes = await provider.volumes()
        let smart = await provider.smartReadings()
        let caches = await provider.scanCaches()

        let forecastedVolumes = lock.withLock { () -> [VolumeStatus] in
            volumes.map { volume in
                var history = freeBytesHistory[volume.mountPath] ?? []
                history.append((now, volume.availableBytes))
                if history.count > Self.maxHistorySamples {
                    history = Array(history.suffix(Self.maxHistorySamples))
                }
                freeBytesHistory[volume.mountPath] = history
                var updated = volume
                updated.freeDaysForecast = Self.daysUntilFull(freeBytesHistory: history)
                return updated
            }
        }

        let totalReclaimable = caches.reduce(UInt64(0)) { $0 + $1.sizeBytes }
        let soonestForecast = forecastedVolumes.compactMap(\.freeDaysForecast).min()
        let smartFailed = smart.contains { $0.status == "fail" }
        let status = (soonestForecast.map { $0 < Self.warnForecastDays } ?? false) || smartFailed ? "warn" : "ok"

        var summary = "\(forecastedVolumes.count) \(forecastedVolumes.count == 1 ? "volume" : "volumes")"
        if totalReclaimable > 0 {
            summary += " · \(Self.formatBytes(totalReclaimable)) reclaimable"
        }
        if let soonestForecast {
            summary += " · disk full in ~\(Int(soonestForecast.rounded())) days"
        }

        return StorageSnapshot(
            timestamp: now,
            volumes: forecastedVolumes,
            smart: smart,
            caches: caches,
            totalReclaimableBytes: totalReclaimable,
            status: status,
            summary: summary
        )
    }

    // MARK: - Pure static helpers

    /// Days until the volume is full, from a free-bytes history ordered oldest
    /// to newest: a least-squares linear regression over (time in days, free
    /// bytes), answered as `latestFree / declineRate`.
    ///
    /// Returns nil when there are fewer than 2 samples, the time span is zero,
    /// or the slope is >= 0 (free space is not declining). Returns 0 when the
    /// latest reading is already 0 bytes free; the result is clamped
    /// non-negative.
    public static func daysUntilFull(freeBytesHistory: [(Date, UInt64)]) -> Double? {
        guard freeBytesHistory.count >= 2 else { return nil }
        let start = freeBytesHistory[0].0
        let points = freeBytesHistory.map {
            ($0.0.timeIntervalSince(start) / 86_400, Double($0.1))
        }
        let span = points[points.count - 1].0 - points[0].0
        guard span > 0 else { return nil }
        let count = Double(points.count)
        let meanX = points.reduce(0.0) { $0 + $1.0 } / count
        let meanY = points.reduce(0.0) { $0 + $1.1 } / count
        var numerator = 0.0
        var denominator = 0.0
        for point in points {
            numerator += (point.0 - meanX) * (point.1 - meanY)
            denominator += (point.0 - meanX) * (point.0 - meanX)
        }
        guard denominator > 0 else { return nil }
        let slope = numerator / denominator // free bytes per day
        guard slope < 0 else { return nil } // not declining
        let latestFree = points[points.count - 1].1
        if latestFree <= 0 { return 0 } // already full
        return max(0, latestFree / -slope)
    }

    /// Read-only parser for `smartctl --json` output. Understands the NVMe
    /// shape (`nvme_smart_health_information_log.percentage_used` /
    /// `temperature` in Kelvin / `power_on_hours`) and the SATA shape
    /// (`smart_status.passed` / `temperature.current` in Celsius /
    /// `power_on_time.hours`), plus top-level arrays and `{"devices": [...]}`
    /// scan forms. Malformed input yields an empty array — never a throw.
    public static func parseSmartctlJSON(_ data: Data) -> [SmartHealthSummary] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let devices: [[String: Any]]
        if let array = json as? [[String: Any]] {
            devices = array
        } else if let dictionary = json as? [String: Any] {
            if let nested = dictionary["devices"] as? [[String: Any]] {
                devices = nested
            } else {
                devices = [dictionary]
            }
        } else {
            return []
        }
        return devices.compactMap { parseSmartctlDevice($0) }
    }

    private static func parseSmartctlDevice(_ dictionary: [String: Any]) -> SmartHealthSummary? {
        let device = dictionary["device"] as? [String: Any]
        var deviceName = "unknown"
        if let name = device?["name"] as? String {
            deviceName = name
        } else if let model = dictionary["model_name"] as? String {
            deviceName = model
        }

        var passed: Bool?
        if let smartStatus = dictionary["smart_status"] as? [String: Any],
           let passedNumber = smartStatus["passed"] as? NSNumber {
            passed = passedNumber.boolValue
        }
        let status = passed.map { $0 ? "ok" : "fail" } ?? "unknown"

        // NVMe: wear, temperature (Kelvin) and power-on hours in one log page.
        if let nvme = dictionary["nvme_smart_health_information_log"] as? [String: Any] {
            let wear = (nvme["percentage_used"] as? NSNumber)?.doubleValue
            let temperatureK = (nvme["temperature"] as? NSNumber)?.doubleValue
            let hours = (nvme["power_on_hours"] as? NSNumber)?.intValue
            return SmartHealthSummary(
                deviceName: deviceName,
                wearPercent: wear,
                temperatureC: temperatureK.map { $0 - 273.15 },
                powerOnHours: hours,
                status: status
            )
        }

        // SATA / ATA: passed status, temperature in Celsius, power-on hours.
        var temperature: Double?
        if let temperatureDictionary = dictionary["temperature"] as? [String: Any],
           let current = temperatureDictionary["current"] as? NSNumber {
            temperature = current.doubleValue
        }
        var hours: Int?
        if let powerOnTime = dictionary["power_on_time"] as? [String: Any],
           let hoursNumber = powerOnTime["hours"] as? NSNumber {
            hours = hoursNumber.intValue
        }
        guard passed != nil || temperature != nil || hours != nil else { return nil }
        return SmartHealthSummary(
            deviceName: deviceName,
            wearPercent: nil,
            temperatureC: temperature,
            powerOnHours: hours,
            status: status
        )
    }

    /// Bounded recursive size of a directory: sums regular files only, skips
    /// symlinks (never followed, never double-counted), and stops after
    /// `maxEntries` filesystem entries so a huge cache cannot stall a sample.
    public static func directorySizeBytes(
        at url: URL,
        maxEntries: Int = 50_000,
        fileManager: FileManager = .default
    ) -> UInt64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return 0 }
        var total: UInt64 = 0
        var visited = 0
        for case let fileURL as URL in enumerator {
            if visited >= maxEntries { break }
            visited += 1
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true { continue }
            guard values.isRegularFile == true else { continue }
            total += UInt64(max(0, values.fileSize ?? 0))
        }
        return total
    }

    /// The roots a clean-to-Trash target must live inside: the parents of the
    /// built-in cache locations (so a cache directory is strictly inside its
    /// root while the root itself is rejected) plus caller-supplied extras
    /// such as the parents of user-listed `node_modules` directories.
    public static func defaultAllowedCacheRoots(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        extraRoots: [URL] = []
    ) -> [URL] {
        let home = homeDirectory
        return [
            appendingComponents(["Library", "Developer", "Xcode"], to: home),
            appendingComponents(["Library", "Developer", "CoreSimulator"], to: home),
            appendingComponents(["Library", "Caches"], to: home),
            appendingComponents([".gradle"], to: home),
        ] + extraRoots
    }

    /// Safe clean-to-Trash: canonicalizes the target and every root
    /// (`resolvingSymlinksInPath().standardizedFileURL`), then rejects the
    /// target when it does not exist, equals a root itself, or is not strictly
    /// inside at least one allowed root — which covers `..` traversal and
    /// symlink escapes. The only mutation is the injected trasher's move;
    /// nothing is ever unlinked or permanently deleted.
    public static func moveCacheToTrash(
        at url: URL,
        allowedRoots: [URL],
        trasher: any CacheTrasher = SystemCacheTrasher()
    ) throws -> URL {
        let manager = FileManager.default
        let canonicalTarget = url.resolvingSymlinksInPath().standardizedFileURL
        guard manager.fileExists(atPath: canonicalTarget.path) else {
            throw StorageError.targetMissing(canonicalTarget.path)
        }
        let canonicalRoots = allowedRoots.map { $0.resolvingSymlinksInPath().standardizedFileURL }
        if canonicalRoots.contains(canonicalTarget) {
            throw StorageError.targetIsAllowedRoot(canonicalTarget.path)
        }
        let strictlyInside = canonicalRoots.contains { root in
            let rootPath = root.path
            if rootPath == "/" { return true }
            return canonicalTarget.path.hasPrefix(rootPath + "/")
        }
        guard strictlyInside else {
            throw StorageError.outsideAllowedRoots(canonicalTarget.path)
        }
        return try trasher.trashItem(at: canonicalTarget)
    }

    // MARK: - Formatting

    /// Locale-independent byte count for summaries ("12.4 GB").
    static func formatBytes(_ bytes: UInt64) -> String {
        let gigabytes = (Double(bytes) / 1_000_000_000 * 10).rounded() / 10
        if gigabytes >= 1 { return "\(gigabytes) GB" }
        let megabytes = (Double(bytes) / 1_000_000 * 10).rounded() / 10
        if megabytes >= 1 { return "\(megabytes) MB" }
        return "\(bytes) B"
    }
}
