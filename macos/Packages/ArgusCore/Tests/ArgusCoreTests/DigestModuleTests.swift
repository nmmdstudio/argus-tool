import ArgusCore
import ArgusShared
import Foundation
import Testing

/// Milestone 12 — Calm Retention (`digest` module): forecast alerts, the
/// notification budget gate (quiet hours, mutes, snoozes, opt-in digest,
/// ≤ 1 non-critical per week), the benchmark note, and the Markdown exports
/// — all asserted against the ROADMAP Do / Never table (no streaks, XP,
/// badges, leaderboards, or re-engagement copy anywhere).
@Suite
struct DigestModuleTests {

    // MARK: - Fixtures & helpers

    /// Fixed UTC calendar so hour-window tests never depend on the machine.
    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!  // GMT+0 always exists
        return calendar
    }()

    private static func at(_ hour: Int, _ minute: Int = 0, day: Int = 29) -> Date {
        let components = DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)
        return utc.date(from: components)!
    }

    private static let bannedWords = ["streak", "xp", "badge", "leaderboard", "miss you"]

    /// Returns the banned words present in the text (empty = calm copy).
    /// Single words match as whole words — "expires" must never trip "xp" —
    /// while multi-word phrases like "miss you" stay substring matches.
    /// Hoisted into a pure function so `#expect` never evaluates closures.
    private static func bannedWordsFound(in text: String) -> [String] {
        let lowered = text.lowercased()
        let tokens = lowered.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).map(String.init)
        return bannedWords.filter { banned in
            if banned.contains(" ") {
                return lowered.contains(banned)
            }
            return tokens.contains(banned)
        }
    }

    private struct ProviderError: Error, Sendable {}

    // MARK: - Forecast alerts

    @Test func forecastAlertsGeneratedForUnhealthyItemsOnly() {
        let alerts = DigestModule.generateForecastAlerts(
            volumes: [
                DiskForecastInput(volumeName: "Macintosh HD", mountPath: "/", daysUntilFull: 8.6),
                DiskForecastInput(volumeName: "Data", mountPath: "/Volumes/data", daysUntilFull: 45),
            ],
            certs: [
                CertExpiryInput(name: "iOS Distribution", daysRemaining: 5),
                CertExpiryInput(name: "Developer ID Application", daysRemaining: 90),
            ],
            backups: [
                BackupAgeInput(providerName: "Time Machine", ageDays: 3.0),
                BackupAgeInput(providerName: "restic", ageDays: 0.5),
            ]
        )

        #expect(alerts.count == 3)  // three unhealthy items; healthy ones ignored
        #expect(alerts.map(\.kind) == [.diskFull, .certExpiry, .backupStale])
        #expect(alerts.map(\.message) == [
            "Disk full in ~9 days",
            "Cert expires in 5 days",
            "Backup 3 days old",
        ])
        #expect(alerts.map(\.target) == ["Macintosh HD", "iOS Distribution", "Time Machine"])
        #expect(alerts.map(\.id) == ["disk:/", "cert:iOS Distribution", "backup:Time Machine"])
        #expect(alerts[0].daysRemaining == 8.6)
        #expect(alerts[1].daysRemaining == 5.0)
        #expect(alerts[2].daysRemaining == 3.0)

        // Every alert carries an action and a stated reason (M12 rule).
        let allHaveActions = alerts.allSatisfy { !$0.actionLabel.isEmpty }
        let allHaveReasons = alerts.allSatisfy { !$0.reason.isEmpty }
        #expect(allHaveActions)
        #expect(allHaveReasons)

        // Calm copy: none of the banned words anywhere in the alert text.
        let allAlertText = alerts
            .map { "\($0.title) \($0.message) \($0.actionLabel) \($0.reason)" }
            .joined(separator: "\n")
        let alertBanned = Self.bannedWordsFound(in: allAlertText)
        #expect(alertBanned.isEmpty)
    }

    @Test func alreadyFullDiskAndExpiredCertUsePlainFacts() {
        let alerts = DigestModule.generateForecastAlerts(
            volumes: [DiskForecastInput(volumeName: "Macintosh HD", mountPath: "/", daysUntilFull: -1.2)],
            certs: [CertExpiryInput(name: "Old cert", daysRemaining: -2)],
            backups: []
        )
        #expect(alerts.map(\.message) == ["Disk full", "Cert expired"])
    }

    // MARK: - Quiet hours

    @Test func quietHoursWrapAroundAndSameDayWindows() {
        let policy = QuietHoursPolicy()  // 22 -> 7
        let insideLateNight = NotificationBudgetGate.isWithinQuietHours(date: Self.at(23), policy: policy, calendar: Self.utc)
        let insideEarlyMorning = NotificationBudgetGate.isWithinQuietHours(date: Self.at(6, 59), policy: policy, calendar: Self.utc)
        let outsideAtSeven = NotificationBudgetGate.isWithinQuietHours(date: Self.at(7), policy: policy, calendar: Self.utc)
        let outsideAfternoon = NotificationBudgetGate.isWithinQuietHours(date: Self.at(14), policy: policy, calendar: Self.utc)
        #expect(insideLateNight)
        #expect(insideEarlyMorning)
        #expect(!outsideAtSeven)
        #expect(!outsideAfternoon)

        // Same-day window: 13 -> 15.
        let sameDay = QuietHoursPolicy(isEnabled: true, startHour: 13, endHour: 15)
        let insideSameDay = NotificationBudgetGate.isWithinQuietHours(date: Self.at(14), policy: sameDay, calendar: Self.utc)
        let beforeSameDay = NotificationBudgetGate.isWithinQuietHours(date: Self.at(12), policy: sameDay, calendar: Self.utc)
        let atEndSameDay = NotificationBudgetGate.isWithinQuietHours(date: Self.at(15), policy: sameDay, calendar: Self.utc)
        #expect(insideSameDay)
        #expect(!beforeSameDay)
        #expect(!atEndSameDay)

        // Equal start/end means never quiet; a disabled policy is never quiet.
        let degenerate = QuietHoursPolicy(isEnabled: true, startHour: 20, endHour: 20)
        let neverQuiet = NotificationBudgetGate.isWithinQuietHours(date: Self.at(23), policy: degenerate, calendar: Self.utc)
        #expect(!neverQuiet)
        let disabled = QuietHoursPolicy(isEnabled: false)
        let disabledNeverQuiet = NotificationBudgetGate.isWithinQuietHours(date: Self.at(23), policy: disabled, calendar: Self.utc)
        #expect(!disabledNeverQuiet)
    }

    // MARK: - Snooze & mute

    @Test func snoozeSuppressesOnlyTheSnoozedAlertUntilExpiry() {
        let policy = QuietHoursPolicy(
            snoozedUntilByID: [
                "disk:/": Self.at(18),  // snoozed until 18:00 the same day
            ]
        )
        let snoozed = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: false,
            at: Self.at(14),  // 14:00 — before the snooze expiry
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(snoozed == .suppressedSnoozed)

        let expiredSnooze = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: false,
            at: Self.at(19),  // after the snooze expiry
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(expiredSnooze == .deliver)

        let otherAlert = NotificationBudgetGate.evaluate(
            alertID: "cert:Old cert",
            kind: "certExpiry",
            isCritical: false,
            at: Self.at(14),
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(otherAlert == .deliver)  // per-alert: only "disk:/" is snoozed
    }

    @Test func mutedKindsSuppressTheWholeKind() {
        let policy = QuietHoursPolicy(mutedKinds: ["diskFull"])
        let muted = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: false,
            at: Self.at(14),
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(muted == .suppressedMuted)

        let otherKind = NotificationBudgetGate.evaluate(
            alertID: "cert:Old cert",
            kind: "certExpiry",
            isCritical: false,
            at: Self.at(14),
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(otherKind == .deliver)
    }

    // MARK: - Off switches & opt-in

    @Test func weeklyDigestRequiresOptInAndDefaultsOff() {
        let digestDecision = NotificationBudgetGate.evaluate(
            alertID: "weekly-digest",
            kind: "weeklyDigest",
            isCritical: false,
            isWeeklyDigest: true,
            at: Self.at(14),
            policy: QuietHoursPolicy(),  // weeklyDigestOptIn = false by default
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(digestDecision == .suppressedDisabled)

        let optedIn = NotificationBudgetGate.evaluate(
            alertID: "weekly-digest",
            kind: "weeklyDigest",
            isCritical: false,
            isWeeklyDigest: true,
            at: Self.at(14),
            policy: QuietHoursPolicy(weeklyDigestOptIn: true),
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(optedIn == .deliver)
    }

    @Test func forecastAlertsSwitchSuppressesNonCriticalOnly() {
        let policy = QuietHoursPolicy(forecastAlertsEnabled: false)
        let nonCritical = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: false,
            at: Self.at(14),
            policy: policy,
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(nonCritical == .suppressedDisabled)

        // Critical alerts ignore the forecast switch, quiet hours, and budget.
        let critical = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: true,
            at: Self.at(23),  // inside quiet hours, budget exhausted
            policy: QuietHoursPolicy(forecastAlertsEnabled: false),
            nonCriticalSentLast7Days: 99,
            calendar: Self.utc
        )
        #expect(critical == .deliver)
    }

    // MARK: - The weekly notification budget (default ≤ 1 non-critical)

    @Test func notificationBudgetDeliversExactlyOneNonCriticalPerWeek() {
        var delivered = 0
        var suppressedAsBudget = 0
        var sentLast7Days = 0
        for day in 22...26 {  // five non-critical forecast alerts across a week
            let decision = NotificationBudgetGate.evaluate(
                alertID: "disk:/alert-\(day)",
                kind: "diskFull",
                isCritical: false,
                at: Self.at(14, day: day),  // outside quiet hours
                policy: QuietHoursPolicy(),  // defaults: maxNonCriticalPerWeek = 1
                nonCriticalSentLast7Days: sentLast7Days,
                calendar: Self.utc
            )
            if decision == .deliver {
                delivered += 1
                sentLast7Days += 1
            } else {
                #expect(decision == .suppressedWeeklyBudget)
                suppressedAsBudget += 1
            }
        }
        #expect(delivered == 1)
        #expect(suppressedAsBudget == 4)
    }

    @Test func quietHoursSuppressNonCriticalBeforeTheBudgetKicksIn() {
        let lateNight = NotificationBudgetGate.evaluate(
            alertID: "disk:/",
            kind: "diskFull",
            isCritical: false,
            at: Self.at(23),  // inside quiet hours, budget untouched
            policy: QuietHoursPolicy(),
            nonCriticalSentLast7Days: 0,
            calendar: Self.utc
        )
        #expect(lateNight == .suppressedQuietHours)
    }

    // MARK: - Benchmark delta note

    @Test func benchmarkDeltaNoteFormatsAndFiltersNoise() {
        let improvement = DigestModule.composeBenchmarkDeltaNote(
            baselineLabel: "Ollama 0.8",
            baselineTokPerSec: 100,
            candidateLabel: "Ollama 0.9",
            candidateTokPerSec: 112.4,
            machineName: "M4 Max"
        )
        #expect(improvement == "M4 Max decode +12% after Ollama 0.9")

        let regression = DigestModule.composeBenchmarkDeltaNote(
            baselineLabel: "Ollama 0.9",
            baselineTokPerSec: 100,
            candidateLabel: "llama.cpp b4",
            candidateTokPerSec: 87.6,
            machineName: "M4 Max"
        )
        #expect(regression == "M4 Max decode -12% after llama.cpp b4")

        let zeroBaseline = DigestModule.composeBenchmarkDeltaNote(
            baselineLabel: "Ollama 0.9",
            baselineTokPerSec: 0,
            candidateLabel: "Ollama 0.9",
            candidateTokPerSec: 100,
            machineName: "M4 Max"
        )
        #expect(zeroBaseline == nil)

        let noise = DigestModule.composeBenchmarkDeltaNote(
            baselineLabel: "Ollama 0.9",
            baselineTokPerSec: 100,
            candidateLabel: "Ollama 0.9.1",
            candidateTokPerSec: 100.4,  // +0.4 % — sub-1 % is noise
            machineName: "M4 Max"
        )
        #expect(noise == nil)
    }

    // MARK: - Weekly digest & spec card exports

    @Test func weeklyDigestReportAndMarkdownExport() {
        let report = DigestModule.buildWeeklyDigest(
            weekStart: Self.at(12, day: 22),
            weekEnd: Self.at(12, day: 28),
            buildHours: 41.5,
            totalTokens: 1_204_556,
            estimatedCostUSD: 21.0,
            hottestMachine: "M4 Max",
            peakTempC: 84.2,
            biggestCacheGrowthName: "Docker",
            biggestCacheGrowthBytes: 12_884_901_888,  // 12 GiB
            benchmarkDeltaNote: "M4 Max decode +12% after Ollama 0.9",
            hardwareHealth: HardwareHealthTrend(
                batteryCycleCount: 310,
                batteryHealthPercent: 92,
                ssdWearPercent: 4,
                fanActiveHours7d: 3.2
            ),
            eventsCount: 3
        )

        #expect(report.buildHours == 41.5)
        #expect(report.totalTokens == 1_204_556)
        #expect(report.estimatedCostUSD == 21.0)
        #expect(report.eventsCount == 3)

        let hasBuildHours = report.highlights.contains { $0.contains("41.5 build hours") }
        let hasTokens = report.highlights.contains { $0.contains("1204556 tokens") }
        let hasHottest = report.highlights.contains { $0.contains("Hottest machine: M4 Max") }
        let hasBenchmark = report.highlights.contains { $0.contains("M4 Max decode +12%") }
        #expect(hasBuildHours)
        #expect(hasTokens)
        #expect(hasHottest)
        #expect(hasBenchmark)

        let markdown = DigestModule.renderWeeklyDigestMarkdown(report)
        #expect(markdown.contains("# Weekly Digest"))
        #expect(markdown.contains("Dec 22"))
        #expect(markdown.contains("41.5 build hours") || markdown.contains("Build hours: 41.5"))
        #expect(markdown.contains("M4 Max decode +12% after Ollama 0.9"))
        #expect(markdown.contains("12.0 GiB"))
        #expect(markdown.contains("Turn off in Settings"))
        let digestBanned = Self.bannedWordsFound(in: markdown)
        #expect(digestBanned.isEmpty)
    }

    @Test func machineSpecCardMarkdownExport() {
        let card = MachineSpecCard(
            hostName: "mac-studio",
            osVersion: "macOS 26.2",
            cpuSummary: "Apple M4 Max, 12-core CPU",
            memoryGB: 64,
            gpuSummary: "40-core GPU",
            enginesSummary: ["Ollama 0.9", "llama.cpp b4"],
            generatedAt: Self.at(12)
        )
        let markdown = DigestModule.renderMachineSpecCardMarkdown(card)
        #expect(markdown.contains("# Machine Spec Card — mac-studio"))
        #expect(markdown.contains("macOS 26.2"))
        #expect(markdown.contains("Apple M4 Max, 12-core CPU"))
        #expect(markdown.contains("64 GB memory"))
        #expect(markdown.contains("40-core GPU"))
        #expect(markdown.contains("Ollama 0.9, llama.cpp b4"))
        #expect(markdown.contains("2026-12-29"))
        let cardBanned = Self.bannedWordsFound(in: markdown)
        #expect(cardBanned.isEmpty)
    }

    // MARK: - Module seam

    @Test func moduleContractMatchesTheSpec() {
        let module = DigestModule(inputs: DigestModule.DigestInputs(
            weeklyDigestOptIn: false,
            activeForecastAlerts: 2,
            eventsCount: 5,
            buildHours: 41.5
        ))
        #expect(module.id == "digest")
        #expect(module.displayName == "Weekly Digest")
        #expect(module.sampleInterval == .seconds(3600))
        #expect(module.actions == [
            ModuleActionDescriptor(id: "export-markdown", title: "Export Digest (Markdown)", risk: .read, targetRequired: false),
            ModuleActionDescriptor(id: "export-spec-card", title: "Export Machine Spec Card", risk: .read, targetRequired: false),
        ])
    }

    @Test func sampleMirrorsTheInjectedInputs() async throws {
        let module = DigestModule(inputs: DigestModule.DigestInputs(
            weeklyDigestOptIn: false,
            activeForecastAlerts: 2,
            eventsCount: 5,
            buildHours: 41.5
        ))
        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "digest")
        #expect(snapshot.status == "ok")
        #expect(snapshot.metrics["weeklyDigestOptIn"] == .bool(false))
        #expect(snapshot.metrics["activeForecastAlerts"] == .number(2))
        #expect(snapshot.metrics["eventsCount"] == .number(5))
        #expect(snapshot.metrics["buildHours"] == .number(41.5))
        #expect(snapshot.summary == "2 forecast alerts · 5 events")

        let availability = await module.availability()
        #expect(availability == .available)
    }

    @Test func sampleThrowsWhenTheProviderThrows() async {
        let module = DigestModule(provider: { throw ProviderError() })
        await #expect(throws: ProviderError.self) {
            _ = try await module.sample()
        }
    }

    // MARK: - Wire round-trips

    @Test func digestModelsCodableRoundTrip() throws {
        let alert = ForecastAlert(
            id: "disk:/",
            kind: .diskFull,
            title: "Disk forecast",
            message: "Disk full in ~9 days",
            target: "Macintosh HD",
            daysRemaining: 9,
            actionLabel: "Open Storage",
            reason: "Forecast alerts are on (Settings → Notifications)."
        )
        let policy = QuietHoursPolicy(
            mutedKinds: ["diskFull"],
            snoozedUntilByID: ["disk:/": Self.at(18)]
        )
        let report = DigestModule.buildWeeklyDigest(
            weekStart: Self.at(12, day: 22),
            weekEnd: Self.at(12, day: 28),
            buildHours: 1,
            totalTokens: 10,
            estimatedCostUSD: 0.5
        )
        let card = MachineSpecCard(
            hostName: "mac-studio",
            osVersion: "macOS 26.2",
            cpuSummary: "Apple M4 Max",
            memoryGB: 64,
            generatedAt: Self.at(12)
        )

        #expect(try roundTrip(alert) == alert)
        #expect(try roundTrip(policy) == policy)
        #expect(try roundTrip(HardwareHealthTrend(batteryCycleCount: 310)) == HardwareHealthTrend(batteryCycleCount: 310))
        #expect(try roundTrip(report) == report)
        #expect(try roundTrip(card) == card)
        #expect(try roundTrip(DiskForecastInput(volumeName: "HD", mountPath: "/", daysUntilFull: 9)) == DiskForecastInput(volumeName: "HD", mountPath: "/", daysUntilFull: 9))
        #expect(try roundTrip(CertExpiryInput(name: "cert", daysRemaining: 5)) == CertExpiryInput(name: "cert", daysRemaining: 5))
        #expect(try roundTrip(BackupAgeInput(providerName: "TM", ageDays: 3)) == BackupAgeInput(providerName: "TM", ageDays: 3))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }
}
