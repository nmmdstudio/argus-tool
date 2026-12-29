import ArgusShared
import Foundation

// MARK: - Notification budget gate

/// The Calm Retention delivery gate (Milestone 12, ROADMAP Do / Never table):
/// quiet hours with wrap-around, per-kind mutes, per-alert snoozes, the two
/// master switches, and the hard cap of at most one non-critical notification
/// per rolling week. Pure functions — no state, no locks.
public enum NotificationBudgetGate {

    /// The verdict for one candidate notification.
    public enum DeliveryDecision: Sendable, Equatable {
        case deliver
        case suppressedQuietHours
        case suppressedMuted
        case suppressedSnoozed
        case suppressedDisabled
        case suppressedWeeklyBudget
    }

    /// True inside the policy's quiet window. Handles midnight wrap-around
    /// (`22 → 7`), same-day windows (`13 → 15`), and treats equal start/end
    /// as "never quiet". A disabled policy is never quiet.
    public static func isWithinQuietHours(
        date: Date,
        policy: QuietHoursPolicy,
        calendar: Calendar = .current
    ) -> Bool {
        guard policy.isEnabled else { return false }
        let startHour = policy.startHour
        let endHour = policy.endHour
        guard startHour != endHour else { return false }
        let hour = calendar.component(.hour, from: date)
        if startHour < endHour {
            return hour >= startHour && hour < endHour
        }
        return hour >= startHour || hour < endHour
    }

    /// Evaluates one candidate notification against the policy. Critical
    /// alerts bypass quiet hours and the weekly budget (never the mutes or
    /// the disabled switches). Evaluation order is fixed:
    /// disabled switches -> muted kind -> active snooze -> quiet hours ->
    /// weekly budget -> deliver.
    public static func evaluate(
        alertID: String,
        kind: String,
        isCritical: Bool,
        isWeeklyDigest: Bool = false,
        at date: Date,
        policy: QuietHoursPolicy,
        nonCriticalSentLast7Days: Int,
        calendar: Calendar = .current
    ) -> DeliveryDecision {
        if isWeeklyDigest, !policy.weeklyDigestOptIn {
            return .suppressedDisabled
        }
        if !isWeeklyDigest, !isCritical, !policy.forecastAlertsEnabled {
            return .suppressedDisabled
        }
        if policy.mutedKinds.contains(kind) {
            return .suppressedMuted
        }
        if let snoozedUntil = policy.snoozedUntilByID[alertID], date < snoozedUntil {
            return .suppressedSnoozed
        }
        if !isCritical {
            if isWithinQuietHours(date: date, policy: policy, calendar: calendar) {
                return .suppressedQuietHours
            }
            if nonCriticalSentLast7Days >= max(0, policy.maxNonCriticalPerWeek) {
                return .suppressedWeeklyBudget
            }
        }
        return .deliver
    }
}

// MARK: - Module

/// The `digest` workstation module (Milestone 12, ARCHITECTURE.md §10):
/// the opt-in weekly digest, calm forecast alerts, and the Markdown exports.
/// Everything is a pure function over injected inputs — the module carries no
/// state and never touches sibling models (ADR-0007 seam discipline).
public struct DigestModule: WorkstationModule, Sendable {

    /// What `sample()` reads: the current digest-facing facts, vended by the
    /// runtime from the local SQLite rollups (the digest never ships them
    /// anywhere — exports are explicit user actions).
    public struct DigestInputs: Sendable, Equatable {
        public var weeklyDigestOptIn: Bool
        public var activeForecastAlerts: Int
        public var eventsCount: Int
        public var buildHours: Double

        public init(
            weeklyDigestOptIn: Bool,
            activeForecastAlerts: Int,
            eventsCount: Int,
            buildHours: Double
        ) {
            self.weeklyDigestOptIn = weeklyDigestOptIn
            self.activeForecastAlerts = activeForecastAlerts
            self.eventsCount = eventsCount
            self.buildHours = buildHours
        }
    }

    public let id = "digest"
    public let displayName = "Weekly Digest"
    public let sampleInterval: Duration = .seconds(3600)
    public let actions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "export-markdown", title: "Export Digest (Markdown)", risk: .read, targetRequired: false),
        ModuleActionDescriptor(id: "export-spec-card", title: "Export Machine Spec Card", risk: .read, targetRequired: false),
    ]

    private let provider: @Sendable () async throws -> DigestInputs

    /// Production init: the runtime injects where the inputs come from.
    public init(provider: @escaping @Sendable () async throws -> DigestInputs) {
        self.provider = provider
    }

    /// Convenience for previews and tests: a module over fixed inputs.
    public init(inputs: DigestInputs) {
        let fixed = inputs
        self.provider = { fixed }
    }

    public func availability() async -> ModuleAvailability {
        .available  // pure computation — always available once registered
    }

    public func sample() async throws -> ModuleSnapshot {
        let inputs = try await provider()
        return ModuleSnapshot(
            moduleID: id,
            timestamp: Date(),
            status: "ok",
            summary: "\(inputs.activeForecastAlerts) forecast alerts · \(inputs.eventsCount) events",
            metrics: [
                "weeklyDigestOptIn": .bool(inputs.weeklyDigestOptIn),
                "activeForecastAlerts": .number(Double(inputs.activeForecastAlerts)),
                "eventsCount": .number(Double(inputs.eventsCount)),
                "buildHours": .number(inputs.buildHours),
            ]
        )
    }
}

// MARK: - Forecast alerts

extension DigestModule {

    /// Factual, calm forecast alerts: "Disk full in ~9 days", "Cert expires
    /// in 5 days", "Backup 3 days old" (ROADMAP M12 phrasing). Healthy items
    /// are ignored; every alert carries an action and a reason naming the
    /// off switch. Deterministic order: volumes, certs, backups.
    public static func generateForecastAlerts(
        volumes: [DiskForecastInput],
        certs: [CertExpiryInput],
        backups: [BackupAgeInput],
        diskWarningDays: Double = 14,
        certWarningDays: Int = 14,
        backupStaleDays: Double = 2
    ) -> [ForecastAlert] {
        let reason = "Forecast alerts are on (Settings → Notifications)."
        var alerts: [ForecastAlert] = []

        for volume in volumes where volume.daysUntilFull < diskWarningDays {
            let message = volume.daysUntilFull <= 0
                ? "Disk full"
                : "Disk full in ~\(Int(volume.daysUntilFull.rounded())) days"
            alerts.append(ForecastAlert(
                id: "disk:\(volume.mountPath)",
                kind: .diskFull,
                title: "Disk forecast",
                message: message,
                target: volume.volumeName,
                daysRemaining: volume.daysUntilFull,
                actionLabel: "Open Storage",
                reason: reason
            ))
        }
        for cert in certs where cert.daysRemaining < certWarningDays {
            let message = cert.daysRemaining <= 0
                ? "Cert expired"
                : "Cert expires in \(cert.daysRemaining) days"
            alerts.append(ForecastAlert(
                id: "cert:\(cert.name)",
                kind: .certExpiry,
                title: "Certificate expiring",
                message: message,
                target: cert.name,
                daysRemaining: Double(cert.daysRemaining),
                actionLabel: "Renew",
                reason: reason
            ))
        }
        for backup in backups where backup.ageDays > backupStaleDays {
            alerts.append(ForecastAlert(
                id: "backup:\(backup.providerName)",
                kind: .backupStale,
                title: "Backup stale",
                message: "Backup \(Int(backup.ageDays.rounded())) days old",
                target: backup.providerName,
                daysRemaining: backup.ageDays,
                actionLabel: "Back Up Now",
                reason: reason
            ))
        }
        return alerts
    }

    /// One-line benchmark delta, e.g. "M4 Max decode +12% after Ollama 0.9".
    /// Nil when the baseline is unusable or the change is sub-1 % noise
    /// (regressions render with a minus sign). `baselineLabel` is accepted
    /// for richer notes later but deliberately absent from the calm one-liner.
    public static func composeBenchmarkDeltaNote(
        baselineLabel: String,
        baselineTokPerSec: Double,
        candidateLabel: String,
        candidateTokPerSec: Double,
        machineName: String
    ) -> String? {
        guard baselineTokPerSec > 0 else { return nil }
        let deltaPercent = (candidateTokPerSec - baselineTokPerSec) / baselineTokPerSec * 100
        guard abs(deltaPercent) >= 1 else { return nil }
        let rounded = Int(deltaPercent.rounded())
        let sign = rounded >= 0 ? "+" : ""
        return "\(machineName) decode \(sign)\(rounded)% after \(candidateLabel)"
    }
}

// MARK: - Weekly digest composition & Markdown exports

extension DigestModule {

    /// Composes the weekly digest report and derives its factual highlights
    /// (build hours, tokens + cost, hottest machine, cache growth, benchmark
    /// note, hardware health, events). `extraHighlights` are appended verbatim.
    public static func buildWeeklyDigest(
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
        extraHighlights: [String] = []
    ) -> WeeklyDigestReport {
        var highlights: [String] = []
        if buildHours > 0 {
            highlights.append("\(String(format: "%.1f", buildHours)) build hours")
        }
        if totalTokens > 0 {
            highlights.append("\(totalTokens) tokens · $\(String(format: "%.2f", estimatedCostUSD)) estimated")
        }
        if let hottestMachine, let peakTempC {
            highlights.append("Hottest machine: \(hottestMachine) (\(Int(peakTempC.rounded())) °C)")
        }
        if let growthName = biggestCacheGrowthName, let growthBytes = biggestCacheGrowthBytes {
            highlights.append("Biggest cache growth: \(growthName) (+\(formatDataSize(growthBytes)))")
        }
        if let benchmarkDeltaNote {
            highlights.append(benchmarkDeltaNote)
        }
        if let hardwareHealth {
            if let batteryHealth = hardwareHealth.batteryHealthPercent {
                highlights.append("Battery health \(Int(batteryHealth.rounded())) %")
            }
            if let cycles = hardwareHealth.batteryCycleCount {
                highlights.append("\(cycles) battery cycles")
            }
        }
        if eventsCount > 0 {
            highlights.append("\(eventsCount) events")
        }
        highlights.append(contentsOf: extraHighlights)

        return WeeklyDigestReport(
            weekStart: weekStart,
            weekEnd: weekEnd,
            buildHours: buildHours,
            totalTokens: totalTokens,
            estimatedCostUSD: estimatedCostUSD,
            hottestMachine: hottestMachine,
            peakTempC: peakTempC,
            biggestCacheGrowthName: biggestCacheGrowthName,
            biggestCacheGrowthBytes: biggestCacheGrowthBytes,
            benchmarkDeltaNote: benchmarkDeltaNote,
            hardwareHealth: hardwareHealth,
            eventsCount: eventsCount,
            highlights: highlights
        )
    }

    /// Markdown export of the digest — plain facts, opt-in note, off switch
    /// named. Date formatters are constructed per call (zero shared state).
    public static func renderWeeklyDigestMarkdown(_ report: WeeklyDigestReport) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        let start = formatter.string(from: report.weekStart)
        formatter.dateFormat = "MMM d, yyyy"
        let end = formatter.string(from: report.weekEnd)

        var lines: [String] = []
        lines.append("# Weekly Digest — \(start) – \(end)")
        lines.append("")
        lines.append("- Build hours: \(String(format: "%.1f", report.buildHours))")
        lines.append("- Tokens: \(report.totalTokens) ($\(String(format: "%.2f", report.estimatedCostUSD)) estimated)")
        if let hottestMachine = report.hottestMachine, let peakTempC = report.peakTempC {
            lines.append("- Hottest machine: \(hottestMachine) (\(Int(peakTempC.rounded())) °C)")
        }
        if let growthName = report.biggestCacheGrowthName, let growthBytes = report.biggestCacheGrowthBytes {
            lines.append("- Biggest cache growth: \(growthName) (+\(formatDataSize(growthBytes)))")
        }
        if let benchmarkDeltaNote = report.benchmarkDeltaNote {
            lines.append("- \(benchmarkDeltaNote)")
        }
        if let health = report.hardwareHealth {
            if let batteryHealth = health.batteryHealthPercent {
                lines.append("- Battery health: \(Int(batteryHealth.rounded())) %")
            }
            if let cycles = health.batteryCycleCount {
                lines.append("- Battery cycles: \(cycles)")
            }
            if let wear = health.ssdWearPercent {
                lines.append("- SSD wear: \(Int(wear.rounded())) %")
            }
            if let fanHours = health.fanActiveHours7d {
                lines.append("- Fan active (7 d): \(String(format: "%.1f", fanHours)) hours")
            }
        }
        if report.eventsCount > 0 {
            lines.append("- Events: \(report.eventsCount)")
        }
        if !report.highlights.isEmpty {
            lines.append("")
            lines.append("## Highlights")
            for highlight in report.highlights {
                lines.append("- \(highlight)")
            }
        }
        lines.append("")
        lines.append("_Opt-in weekly digest. Turn off in Settings → Notifications._")
        return lines.joined(separator: "\n")
    }

    /// Markdown export of the machine spec card — paste-ready for issues and
    /// forums (nothing sensitive beyond what the fields carry).
    public static func renderMachineSpecCardMarkdown(_ card: MachineSpecCard) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let generated = formatter.string(from: card.generatedAt)
        let memory = card.memoryGB.rounded() == card.memoryGB
            ? "\(Int(card.memoryGB)) GB"
            : String(format: "%.1f GB", card.memoryGB)

        var lines: [String] = []
        lines.append("# Machine Spec Card — \(card.hostName)")
        lines.append("")
        lines.append("- \(card.osVersion)")
        lines.append("- \(card.cpuSummary)")
        lines.append("- \(memory) memory")
        if let gpuSummary = card.gpuSummary {
            lines.append("- \(gpuSummary)")
        }
        if !card.enginesSummary.isEmpty {
            lines.append("- Engines: \(card.enginesSummary.joined(separator: ", "))")
        }
        lines.append("")
        lines.append("_Generated \(generated) by Argus._")
        return lines.joined(separator: "\n")
    }

    /// GiB/MiB with one decimal — enough for a digest line, no false precision.
    private static func formatDataSize(_ bytes: Int64) -> String {
        let gib = Double(bytes) / 1_073_741_824
        if abs(gib) >= 1 {
            return String(format: "%.1f GiB", gib)
        }
        return String(format: "%.1f MiB", Double(bytes) / 1_048_576)
    }
}
