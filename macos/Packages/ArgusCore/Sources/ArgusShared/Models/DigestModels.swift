import Foundation

// MARK: - Forecast inputs
//
// Small, self-contained inputs so the digest compiles with zero cross-track
// coupling: the workstation/storage tracks vend these values from their own
// models; the digest never imports them (ADR-0007, Milestone 12).

/// One disk-full forecast, as produced by the storage module's volume math.
public struct DiskForecastInput: Sendable, Equatable, Codable {
    /// Human volume name, e.g. "Macintosh HD".
    public var volumeName: String
    /// Mount point, e.g. "/" — the stable alert identity.
    public var mountPath: String
    /// Days until the volume is full; negative means already full.
    public var daysUntilFull: Double

    public init(volumeName: String, mountPath: String, daysUntilFull: Double) {
        self.volumeName = volumeName
        self.mountPath = mountPath
        self.daysUntilFull = daysUntilFull
    }
}

/// One certificate/identity expiry, as produced by the workstation module.
public struct CertExpiryInput: Sendable, Equatable, Codable {
    public var name: String
    /// Days until expiry; negative means already expired.
    public var daysRemaining: Int

    public init(name: String, daysRemaining: Int) {
        self.name = name
        self.daysRemaining = daysRemaining
    }
}

/// One backup staleness reading, as produced by the workstation module.
public struct BackupAgeInput: Sendable, Equatable, Codable {
    public var providerName: String
    /// Days since the last successful backup.
    public var ageDays: Double

    public init(providerName: String, ageDays: Double) {
        self.providerName = providerName
        self.ageDays = ageDays
    }
}

// MARK: - Forecast alert

/// One calm forecast alert ("Disk full in ~9 days"). `reason` states why the
/// user sees it and points at the off switch — Milestone 12's "every
/// notification type has an off switch and a stated reason" rule.
public struct ForecastAlert: Identifiable, Sendable, Equatable, Codable {
    /// Alert kind. Raw values are cross-platform wire strings.
    public enum Kind: String, Sendable, Equatable, Codable, CaseIterable {
        case diskFull
        case certExpiry
        case backupStale
    }

    public var id: String
    public var kind: Kind
    public var title: String
    /// Factual, calm phrasing: "Disk full in ~9 days" — never alarm copy.
    public var message: String
    /// What the alert is about (volume name, cert name, provider name).
    public var target: String
    /// Kind-dependent countdown: days until the disk fills / the cert
    /// expires; for `.backupStale` the days the backup has been stale.
    public var daysRemaining: Double
    /// The one action the alert offers (no notification without an action).
    public var actionLabel: String
    /// Why the user sees this, naming the off switch.
    public var reason: String

    public init(
        id: String,
        kind: Kind,
        title: String,
        message: String,
        target: String,
        daysRemaining: Double,
        actionLabel: String,
        reason: String
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.message = message
        self.target = target
        self.daysRemaining = daysRemaining
        self.actionLabel = actionLabel
        self.reason = reason
    }
}

// MARK: - Notification policy

/// The complete notification policy (Milestone 12 Calm Retention): quiet
/// hours, per-kind mutes, per-alert snoozes, and the two master switches —
/// the weekly digest is **opt-in**, forecast alerts can be turned off, and
/// the default install sends at most one non-critical notification per week.
public struct QuietHoursPolicy: Sendable, Equatable, Codable {
    public var isEnabled: Bool = true
    /// Quiet window start hour (local, 0–23). The window wraps midnight when
    /// `startHour > endHour` (22 → 7); equal hours mean never quiet.
    public var startHour: Int = 22
    public var endHour: Int = 7
    /// "Mute this kind" — kind raw values ("diskFull", "certExpiry", …).
    public var mutedKinds: Set<String> = []
    /// Per-alert snoozes: alert id -> deliver-again-after date.
    public var snoozedUntilByID: [String: Date] = [:]
    /// Weekly digest is opt-in — `false` by default (ROADMAP M12).
    public var weeklyDigestOptIn: Bool = false
    /// Off switch for forecast (non-critical) alerts.
    public var forecastAlertsEnabled: Bool = true
    /// Hard cap on delivered non-critical notifications per rolling week.
    public var maxNonCriticalPerWeek: Int = 1

    public init(
        isEnabled: Bool = true,
        startHour: Int = 22,
        endHour: Int = 7,
        mutedKinds: Set<String> = [],
        snoozedUntilByID: [String: Date] = [:],
        weeklyDigestOptIn: Bool = false,
        forecastAlertsEnabled: Bool = true,
        maxNonCriticalPerWeek: Int = 1
    ) {
        self.isEnabled = isEnabled
        self.startHour = startHour
        self.endHour = endHour
        self.mutedKinds = mutedKinds
        self.snoozedUntilByID = snoozedUntilByID
        self.weeklyDigestOptIn = weeklyDigestOptIn
        self.forecastAlertsEnabled = forecastAlertsEnabled
        self.maxNonCriticalPerWeek = maxNonCriticalPerWeek
    }
}

// MARK: - Weekly digest

/// Hardware health trend numbers for the weekly digest (all optional —
/// whatever the platform could read this week).
public struct HardwareHealthTrend: Sendable, Equatable, Codable {
    public var batteryCycleCount: Int?
    /// 0–100.
    public var batteryHealthPercent: Double?
    /// 0–100 consumed wear.
    public var ssdWearPercent: Double?
    public var fanActiveHours7d: Double?

    public init(
        batteryCycleCount: Int? = nil,
        batteryHealthPercent: Double? = nil,
        ssdWearPercent: Double? = nil,
        fanActiveHours7d: Double? = nil
    ) {
        self.batteryCycleCount = batteryCycleCount
        self.batteryHealthPercent = batteryHealthPercent
        self.ssdWearPercent = ssdWearPercent
        self.fanActiveHours7d = fanActiveHours7d
    }
}

/// The opt-in weekly digest (one notification or none, Monday). Plain facts,
/// no gamification — see the ROADMAP M12 Do / Never table.
public struct WeeklyDigestReport: Sendable, Equatable, Codable {
    public var weekStart: Date
    public var weekEnd: Date
    public var buildHours: Double
    public var totalTokens: Int
    public var estimatedCostUSD: Double
    public var hottestMachine: String?
    public var peakTempC: Double?
    public var biggestCacheGrowthName: String?
    public var biggestCacheGrowthBytes: Int64?
    /// e.g. "M4 Max decode +12% after Ollama 0.9" (nil when no meaningful delta).
    public var benchmarkDeltaNote: String?
    public var hardwareHealth: HardwareHealthTrend?
    public var eventsCount: Int
    /// Derived factual highlights, one line each.
    public var highlights: [String]

    public init(
        weekStart: Date,
        weekEnd: Date,
        buildHours: Double,
        totalTokens: Int,
        estimatedCostUSD: Double,
        hottestMachine: String? = nil,
        peakTempC: Double? = nil,
        biggestCacheGrowthName: String? = nil,
        biggestCacheGrowthBytes: Int64? = nil,
        benchmarkDeltaNote: String? = nil,
        hardwareHealth: HardwareHealthTrend? = nil,
        eventsCount: Int = 0,
        highlights: [String] = []
    ) {
        self.weekStart = weekStart
        self.weekEnd = weekEnd
        self.buildHours = buildHours
        self.totalTokens = totalTokens
        self.estimatedCostUSD = estimatedCostUSD
        self.hottestMachine = hottestMachine
        self.peakTempC = peakTempC
        self.biggestCacheGrowthName = biggestCacheGrowthName
        self.biggestCacheGrowthBytes = biggestCacheGrowthBytes
        self.benchmarkDeltaNote = benchmarkDeltaNote
        self.hardwareHealth = hardwareHealth
        self.eventsCount = eventsCount
        self.highlights = highlights
    }
}

/// The machine spec card export — paste-ready for issues and forums.
public struct MachineSpecCard: Sendable, Equatable, Codable {
    public var hostName: String
    public var osVersion: String
    /// e.g. "Apple M4 Max, 12-core CPU".
    public var cpuSummary: String
    public var memoryGB: Double
    public var gpuSummary: String?
    /// Installed Local AI engines, e.g. ["Ollama 0.9", "llama.cpp b4"].
    public var enginesSummary: [String]
    public var generatedAt: Date

    public init(
        hostName: String,
        osVersion: String,
        cpuSummary: String,
        memoryGB: Double,
        gpuSummary: String? = nil,
        enginesSummary: [String] = [],
        generatedAt: Date
    ) {
        self.hostName = hostName
        self.osVersion = osVersion
        self.cpuSummary = cpuSummary
        self.memoryGB = memoryGB
        self.gpuSummary = gpuSummary
        self.enginesSummary = enginesSummary
        self.generatedAt = generatedAt
    }
}
