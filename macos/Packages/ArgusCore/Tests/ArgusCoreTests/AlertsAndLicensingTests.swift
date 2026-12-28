import ArgusCore
import Foundation
import Testing

/// AlertEngine (sustained thresholds, cooldown, every metric kind) and
/// LicenseManager (Free/Pro gating, offline grace, activation, persistence)
/// coverage (ROADMAP M6).

// MARK: - File fixtures

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)  // 2023-11-14T22:13:20Z

private func makeSnapshot(
    at date: Date,
    cpu: Double = 10,
    memUsed: UInt64 = 2_000,
    memTotal: UInt64 = 8_000,
    pressure: MemoryMetrics.Pressure = .nominal,
    thermal: ThermalReading? = nil
) -> SystemSnapshot {
    SystemSnapshot(
        timestamp: date,
        cpu: CpuMetrics(usagePercent: cpu),
        memory: MemoryMetrics(totalBytes: memTotal, usedBytes: memUsed, pressure: pressure),
        thermal: thermal,
        network: NetworkThroughput(bytesPerSecondIn: 0, bytesPerSecondOut: 0)
    )
}

private func makeRule(
    _ kind: AlertMetricKind,
    sustained: TimeInterval,
    cooldown: TimeInterval = 300,
    severity: AlertSeverity = .warning,
    enabled: Bool = true,
    id: String = "test-rule"
) -> AlertRule {
    AlertRule(
        id: id,
        name: "Test Rule",
        kind: kind,
        sustainedSeconds: sustained,
        cooldownSeconds: cooldown,
        severity: severity,
        isEnabled: enabled
    )
}

private func makePort(
    _ port: UInt16,
    transport: PortEntry.Transport = .tcp,
    pid: Int32
) -> PortEntry {
    PortEntry(port: port, transport: transport, pid: pid, processName: "proc\(pid)")
}

@Suite
struct AlertsAndLicensingTests {

    // MARK: - AlertEngine

    @Suite
    struct AlertEngineTests {

        @Test func doesNotFireBeforeSustainedThreshold() throws {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 30)])
            let hot = makeSnapshot(at: t0, cpu: 95)

            #expect(engine.evaluate(snapshot: hot, now: t0).isEmpty)
            #expect(engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(29)).isEmpty)

            let events = engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(30))
            #expect(events.count == 1)
            let event = try #require(events.first)
            #expect(event.ruleID == "test-rule")
            #expect(event.severity == .warning)
            #expect(event.timestamp == t0.addingTimeInterval(30))
        }

        @Test func firesOnceSustainedThenHoldsThroughImmediateRechecks() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 30)])
            let hot = makeSnapshot(at: t0, cpu: 95)

            // First observation of the breach starts the sustained timer.
            #expect(engine.evaluate(snapshot: hot, now: t0).isEmpty)
            #expect(engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(30)).count == 1)
            // Still breaching one second later, but inside the cooldown window.
            #expect(engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(31)).isEmpty)
        }

        @Test func resetsBreachTimerWhenMetricRecovers() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 30)])

            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 95), now: t0).isEmpty)
            // Recovers at t0+10 → the breach timer clears.
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 50), now: t0.addingTimeInterval(10)).isEmpty)
            // A fresh breach starts at t0+20; only 29s of it have elapsed at t0+49.
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 95), now: t0.addingTimeInterval(20)).isEmpty)
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 95), now: t0.addingTimeInterval(49)).isEmpty)
            // 30s after the restart the alert fires.
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 95), now: t0.addingTimeInterval(50)).count == 1)
        }

        @Test func enforcesCooldownAcrossRepeatedBreaches() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 0, cooldown: 300)])
            let hot = makeSnapshot(at: t0, cpu: 95)

            #expect(engine.evaluate(snapshot: hot, now: t0).count == 1)
            #expect(engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(299)).isEmpty)

            let reFired = engine.evaluate(snapshot: hot, now: t0.addingTimeInterval(300))
            #expect(reFired.count == 1)
            #expect(reFired.first?.timestamp == t0.addingTimeInterval(300))
        }

        @Test func disabledRuleNeverFires() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 0, enabled: false)])
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 99), now: t0).isEmpty)
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 99), now: t0.addingTimeInterval(600)).isEmpty)
        }

        @Test func highCPUFiresAtThreshold() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 0)])
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 90), now: t0).count == 1)
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 89.9), now: t0).isEmpty)
        }

        @Test func highMemoryFiresOnUsedPercent() {
            var engine = AlertEngine(rules: [makeRule(.highMemory(thresholdPercent: 90), sustained: 0)])
            // 7,600 / 8,000 = 95%.
            let nearlyFull = makeSnapshot(at: t0, memUsed: 7_600, memTotal: 8_000)
            #expect(engine.evaluate(snapshot: nearlyFull, now: t0).count == 1)

            let halfFull = makeSnapshot(at: t0, memUsed: 4_000, memTotal: 8_000)
            #expect(engine.evaluate(snapshot: halfFull, now: t0).isEmpty)
        }

        @Test func criticalMemoryPressureFiresAsCriticalSeverity() {
            var engine = AlertEngine(rules: [
                makeRule(.memoryPressureCritical, sustained: 0, severity: .critical)
            ])
            let pressured = makeSnapshot(at: t0, pressure: .critical)
            let events = engine.evaluate(snapshot: pressured, now: t0)
            #expect(events.count == 1)
            #expect(events.first?.severity == .critical)

            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, pressure: .warning), now: t0).isEmpty)
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0, pressure: .nominal), now: t0).isEmpty)
        }

        @Test func highThermalFiresOnlyWithAReading() {
            var engine = AlertEngine(rules: [
                makeRule(.highThermal(thresholdCelsius: 85), sustained: 0, severity: .critical)
            ])
            let hot = makeSnapshot(at: t0, thermal: ThermalReading(sensor: "GPU", celsius: 90))
            let events = engine.evaluate(snapshot: hot, now: t0)
            #expect(events.count == 1)
            #expect(events.first?.severity == .critical)
            #expect(events.first?.message.contains("GPU") == true)

            // No thermal sensor this tick → no claim of a breach.
            #expect(engine.evaluate(snapshot: makeSnapshot(at: t0), now: t0).isEmpty)
            let cool = makeSnapshot(at: t0, thermal: ThermalReading(sensor: "GPU", celsius: 60))
            #expect(engine.evaluate(snapshot: cool, now: t0).isEmpty)
        }

        @Test func duplicatePortNeedsTwoDistinctPIDsOnSameTransportPort() {
            var engine = AlertEngine(rules: [makeRule(.duplicatePort, sustained: 0)])

            let conflict = engine.evaluate(
                snapshot: makeSnapshot(at: t0),
                ports: [makePort(3000, pid: 111), makePort(3000, pid: 222)],
                now: t0
            )
            #expect(conflict.count == 1)
            #expect(conflict.first?.title == "Duplicate port binding")
            #expect(conflict.first?.message.contains("3000") == true)

            // Same PID on both rows is not a conflict.
            #expect(
                engine.evaluate(
                    snapshot: makeSnapshot(at: t0),
                    ports: [makePort(3000, pid: 111), makePort(3000, pid: 111)],
                    now: t0
                ).isEmpty
            )
            // Different ports, or same number on different transports, are fine.
            #expect(
                engine.evaluate(
                    snapshot: makeSnapshot(at: t0),
                    ports: [makePort(3000, pid: 111), makePort(3001, pid: 222)],
                    now: t0
                ).isEmpty
            )
            #expect(
                engine.evaluate(
                    snapshot: makeSnapshot(at: t0),
                    ports: [makePort(3000, transport: .tcp, pid: 111), makePort(3000, transport: .udp, pid: 222)],
                    now: t0
                ).isEmpty
            )
        }

        @Test func usesSnapshotTimestampWhenNowIsOmitted() {
            var engine = AlertEngine(rules: [makeRule(.highCPU(thresholdPercent: 90), sustained: 0)])
            let events = engine.evaluate(snapshot: makeSnapshot(at: t0, cpu: 95))
            #expect(events.count == 1)
            #expect(events.first?.timestamp == t0)
        }

        @Test func defaultsMatchTheRoadmapThresholds() throws {
            let defaults = AlertRule.defaults
            #expect(defaults.count == 5)
            #expect(Set(defaults.map(\.id)).count == 5)
            #expect(defaults.allSatisfy { $0.isEnabled })
            #expect(defaults.allSatisfy { $0.cooldownSeconds == 300 })

            func rule(_ id: String) throws -> AlertRule {
                try #require(defaults.first { $0.id == id })
            }

            #expect(try rule("high-cpu").kind == .highCPU(thresholdPercent: 90))
            #expect(try rule("high-cpu").sustainedSeconds == 30)
            #expect(try rule("high-cpu").severity == .warning)

            #expect(try rule("high-memory").kind == .highMemory(thresholdPercent: 90))
            #expect(try rule("high-memory").sustainedSeconds == 30)
            #expect(try rule("high-memory").severity == .warning)

            #expect(try rule("memory-pressure-critical").kind == .memoryPressureCritical)
            #expect(try rule("memory-pressure-critical").sustainedSeconds == 10)
            #expect(try rule("memory-pressure-critical").severity == .critical)

            #expect(try rule("high-thermal").kind == .highThermal(thresholdCelsius: 85))
            #expect(try rule("high-thermal").sustainedSeconds == 15)
            #expect(try rule("high-thermal").severity == .critical)

            #expect(try rule("duplicate-port").kind == .duplicatePort)
            #expect(try rule("duplicate-port").sustainedSeconds == 0)
            #expect(try rule("duplicate-port").severity == .warning)
        }

        @Test func defaultEngineFiresCriticalPressureAfterTenSeconds() {
            var engine = AlertEngine()  // AlertRule.defaults
            let pressured = makeSnapshot(at: t0, pressure: .critical)
            #expect(engine.evaluate(snapshot: pressured, now: t0).isEmpty)
            let events = engine.evaluate(snapshot: pressured, now: t0.addingTimeInterval(10))
            #expect(events.count == 1)
            #expect(events.first?.ruleID == "memory-pressure-critical")
            #expect(events.first?.severity == .critical)
        }
    }

    // MARK: - LicenseManager

    @Suite
    struct LicenseManagerTests {

        @Test func featureTiersMatchTheRoadmapSplit() {
            #expect(
                ArgusFeature.allCases.filter { !$0.requiresPro }
                    == [.localMonitoring, .devToolkit, .csvJsonExport, .tier1LanVpnFleet]
            )
            #expect(
                ArgusFeature.allCases.filter { $0.requiresPro }
                    == [.extendedTrends, .customAlertRules, .proStatelessRelay]
            )
        }

        @Test func freeFeaturesUnlockInFreeAndGraceExpiredStates() {
            for state in [LicenseState.free, .graceExpired(maskedKey: "••••-1234")] {
                #expect(state.tier == .free)
                for feature in ArgusFeature.allCases {
                    #expect(LicenseManager.isUnlocked(feature, state: state, now: t0) == !feature.requiresPro)
                }
            }
        }

        @Test func proStateUnlocksEverythingWithinGrace() {
            let state = LicenseState.pro(
                maskedKey: "••••-1234",
                validatedAt: t0,
                offlineGraceUntil: t0.addingTimeInterval(LicenseManager.offlineGraceInterval)
            )
            #expect(state.tier == .pro)
            for feature in ArgusFeature.allCases {
                #expect(LicenseManager.isUnlocked(feature, state: state, now: t0))
            }
            // The final instant of the grace window is still valid.
            #expect(
                LicenseManager.isUnlocked(
                    .customAlertRules,
                    state: state,
                    now: t0.addingTimeInterval(LicenseManager.offlineGraceInterval)
                )
            )
            // The stored state passes through unchanged while within grace.
            #expect(LicenseManager.effectiveState(state, now: t0) == state)
            #expect(LicenseManager.effectiveState(.free, now: t0) == .free)
        }

        @Test func graceExpiresAfterOfflineGraceUntil() throws {
            let state = LicenseState.pro(
                maskedKey: "••••-1234",
                validatedAt: t0,
                offlineGraceUntil: t0.addingTimeInterval(LicenseManager.offlineGraceInterval)
            )
            let past = t0.addingTimeInterval(LicenseManager.offlineGraceInterval + 1)

            let effective = LicenseManager.effectiveState(state, now: past)
            if case let .graceExpired(maskedKey) = effective {
                #expect(maskedKey == "••••-1234")
            } else {
                Issue.record("expected .graceExpired, got \(effective)")
            }

            // isUnlocked applies the effective state itself.
            #expect(!LicenseManager.isUnlocked(.extendedTrends, state: state, now: past))
            #expect(!LicenseManager.isUnlocked(.proStatelessRelay, state: state, now: past))
            // Free features survive the expiry.
            #expect(LicenseManager.isUnlocked(.csvJsonExport, state: state, now: past))
        }

        @Test func maskKeyHidesPrefixAndHandlesShortKeys() {
            #expect(LicenseManager.maskKey("8f3c2a1b9d4e4c5f8a7b6c5d4e3f2a1b") == "••••-2a1b")
            #expect(LicenseManager.maskKey("key-1234") == "••••-1234")
            #expect(LicenseManager.maskKey("ab") == "••••-ab")
            #expect(LicenseManager.maskKey("") == "")
            #expect(LicenseManager.maskKey("   ") == "")
            #expect(LicenseManager.maskKey("  1234  ") == "••••-1234")
        }

        @Test func activateSucceedsWithValidatorTrue() async throws {
            let state = await LicenseManager.activate(
                key: "  abcdef-1234  ",
                instanceName: "Studio",
                now: t0,
                validate: { _, _ in true }
            )
            guard case let .pro(maskedKey, validatedAt, offlineGraceUntil) = state else {
                Issue.record("expected .pro, got \(state)")
                return
            }
            #expect(maskedKey == "••••-1234")
            #expect(validatedAt == t0)
            #expect(offlineGraceUntil == t0.addingTimeInterval(LicenseManager.offlineGraceInterval))
        }

        @Test func activateFailsOnFalseOrError() async {
            let rejected = await LicenseManager.activate(
                key: "stolen-key",
                instanceName: "Studio",
                now: t0,
                validate: { _, _ in false }
            )
            #expect(rejected == .free)

            struct NetworkDown: Error {}
            let failed = await LicenseManager.activate(
                key: "real-key",
                instanceName: "Studio",
                now: t0,
                validate: { _, _ in throw NetworkDown() }
            )
            #expect(failed == .free)
        }

        @Test func activateSkipsValidationForEmptyKey() async {
            actor CallLog {
                var count = 0
                func record() { count += 1 }
            }
            let log = CallLog()

            for key in ["", "    "] {
                let state = await LicenseManager.activate(
                    key: key,
                    instanceName: "Studio",
                    now: t0,
                    validate: { _, _ in
                        await log.record()
                        return true
                    }
                )
                #expect(state == .free)
            }
            #expect(await log.count == 0)
        }

        @Test func stateRoundTripsThroughJSON() throws {
            let pro = LicenseState.pro(
                maskedKey: "••••-1234",
                validatedAt: t0,
                offlineGraceUntil: t0.addingTimeInterval(LicenseManager.offlineGraceInterval)
            )
            #expect(try LicenseManager.decodeState(from: LicenseManager.encodeState(pro)) == pro)
            #expect(try LicenseManager.decodeState(from: LicenseManager.encodeState(.free)) == .free)
            #expect(
                try LicenseManager.decodeState(from: LicenseManager.encodeState(.graceExpired(maskedKey: "••••-9z")))
                    == .graceExpired(maskedKey: "••••-9z")
            )

            #expect(LicenseManager.configKey == "license_state_json")
            #expect(throws: DecodingError.self) {
                try LicenseManager.decodeState(from: "definitely not json")
            }
        }
    }
}
