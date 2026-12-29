import ArgusCore
import Foundation
import Testing

// Milestone 9 usage module: ccusage-compatible log parsers (with streaming
// dedup), silent failure on malformed lines and missing directories, pricing
// resolution and override round-trips, local-vs-cloud savings math, the
// WorkstationModule seam (availability / sample) and the sync opt-in filter.
//
// All fixtures live in per-test temp directories; no test ever reads the real
// home directory (the `sources` helper passes every directory explicitly).

@Suite
struct UsageModuleTests {
    /// 2026-01-01T12:00:00Z — midday UTC, so "today" fixtures at 10:00/11:00
    /// are unambiguous.
    private let now = Date(timeIntervalSince1970: 1_767_268_800)

    /// Simple exact pricing: $1/M input, $2/M output, $0.5/M cache read,
    /// $0.25/M cache write. Prefix `test-model` matches `test-model-x` etc.
    private let testPricing = [
        ModelPricing(
            modelPrefix: "test-model",
            inputPerMillionUSD: 1.0,
            outputPerMillionUSD: 2.0,
            cacheReadPerMillionUSD: 0.5,
            cacheWritePerMillionUSD: 0.25
        ),
    ]

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("UsageModuleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ content: String, named name: String, in directory: URL) throws {
        try content.write(
            to: directory.appendingPathComponent(name),
            atomically: true,
            encoding: .utf8
        )
    }

    /// Every directory explicit — nil means "not installed", never the real
    /// home directory defaults.
    private func sources(
        claude: URL? = nil,
        codex: URL? = nil,
        gemini: URL? = nil,
        cursor: URL? = nil
    ) -> UsageModule.Sources {
        UsageModule.Sources(
            claudeProjectsDirectory: claude,
            codexSessionsDirectory: codex,
            geminiDirectory: gemini,
            cursorDirectory: cursor
        )
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Models

    @Test func agentKindsUseDisplayRawValues() {
        #expect(CodingAgentKind.allCases.count == 5)
        #expect(CodingAgentKind.claudeCode.rawValue == "Claude Code")
        #expect(CodingAgentKind.codex.rawValue == "Codex")
        #expect(CodingAgentKind.cursor.rawValue == "Cursor")
        #expect(CodingAgentKind.geminiCLI.rawValue == "Gemini CLI")
        #expect(CodingAgentKind.localAI.rawValue == "Local AI")
    }

    @Test func tokenCountsSumAndTotal() {
        let a = TokenCounts(inputTokens: 1, outputTokens: 2, cacheReadTokens: 3, cacheWriteTokens: 4)
        let b = TokenCounts(inputTokens: 10, outputTokens: 20, cacheReadTokens: 30, cacheWriteTokens: 40)
        let sum = a + b
        #expect(sum == TokenCounts(inputTokens: 11, outputTokens: 22, cacheReadTokens: 33, cacheWriteTokens: 44))
        #expect(sum.totalTokens == 110)
        #expect(TokenCounts.zero.totalTokens == 0)
        #expect(TokenCounts.zero + a == a)
    }

    @Test func pricingCostUSDScalesPerMillion() {
        let pricing = ModelPricing(
            modelPrefix: "m",
            inputPerMillionUSD: 1.0,
            outputPerMillionUSD: 2.0,
            cacheReadPerMillionUSD: 0.5,
            cacheWritePerMillionUSD: 0.25
        )
        let tokens = TokenCounts(
            inputTokens: 1_000_000,
            outputTokens: 500_000,
            cacheReadTokens: 2_000_000,
            cacheWriteTokens: 400_000
        )
        // 1.00 + 1.00 + 1.00 + 0.10
        #expect(abs(pricing.costUSD(for: tokens) - 3.1) < 1e-9)
        #expect(pricing.costUSD(for: .zero) == 0)
    }

    @Test func pricingResolveLongestPrefixWins() {
        let table = [
            ModelPricing(
                modelPrefix: "gemini-2.5",
                inputPerMillionUSD: 1, outputPerMillionUSD: 1,
                cacheReadPerMillionUSD: 0, cacheWritePerMillionUSD: 0
            ),
            ModelPricing(
                modelPrefix: "gemini-2.5-pro",
                inputPerMillionUSD: 2, outputPerMillionUSD: 2,
                cacheReadPerMillionUSD: 0, cacheWritePerMillionUSD: 0
            ),
        ]
        #expect(ModelPricing.resolve(model: "gemini-2.5-pro-exp-0325", in: table)?.modelPrefix == "gemini-2.5-pro")
        // Case-insensitive, and the shorter prefix still matches other tiers.
        #expect(ModelPricing.resolve(model: "Gemini-2.5-Flash", in: table)?.modelPrefix == "gemini-2.5")
        #expect(
            ModelPricing.resolve(model: "claude-sonnet-4-5-20250929", in: ModelPricing.defaults)?.modelPrefix
                == "claude-sonnet"
        )
        #expect(ModelPricing.resolve(model: "totally-unknown", in: ModelPricing.defaults) == nil)
    }

    @Test func pricingTableRoundTripsThroughModuleCodec() throws {
        let module = UsageModule(sources: sources(), pricingTable: testPricing)
        let custom = testPricing + [
            ModelPricing(
                modelPrefix: "custom",
                inputPerMillionUSD: 9, outputPerMillionUSD: 9,
                cacheReadPerMillionUSD: 9, cacheWritePerMillionUSD: 9
            ),
        ]
        #expect(try module.decodePricing(module.encodePricing(custom)) == custom)
        #expect(try module.decodePricing(module.encodePricing(ModelPricing.defaults)) == ModelPricing.defaults)
    }

    @Test func decodePricingThrowsOnMalformedJSON() {
        let module = UsageModule(sources: sources())
        #expect(throws: (any Error).self) {
            try module.decodePricing("this is not json")
        }
    }

    @Test func usageModelsRoundTrip() throws {
        let summary = UsageSummary(
            timestamp: now,
            todayTokens: TokenCounts(inputTokens: 1, outputTokens: 2, cacheReadTokens: 3, cacheWriteTokens: 4),
            todayCostUSD: 0.5,
            sevenDayCostUSD: 1.5,
            thirtyDayCostUSD: 2.5,
            localTokens: 10,
            cloudTokens: 20,
            estimatedLocalSavingsUSD: 0.00003,
            byDay: [
                DailyUsageBucket(
                    id: "2026-01-01|Claude Code|alpha|test-model-x",
                    date: "2026-01-01",
                    agent: .claudeCode,
                    project: "alpha",
                    model: "test-model-x",
                    tokens: .zero,
                    estimatedCostUSD: 0.25
                ),
            ],
            byProject: [
                ProjectUsageSummary(
                    id: "alpha",
                    project: "alpha",
                    tokens: .zero,
                    estimatedCostUSD: 0.25,
                    agents: [.claudeCode, .codex]
                ),
            ],
            quotaWindows: [
                QuotaWindowStatus(
                    id: "Claude Code|5h",
                    agent: .claudeCode,
                    windowLabel: "5h",
                    tokensUsed: 100,
                    tokensLimit: 1_000,
                    resetsAt: now
                ),
            ]
        )
        #expect(try roundTrip(summary) == summary)

        // Nil optionals round-trip too, and Identifiable ids are stable.
        let openQuota = QuotaWindowStatus(
            id: "Codex|weekly",
            agent: .codex,
            windowLabel: "weekly",
            tokensUsed: 0,
            tokensLimit: nil,
            resetsAt: nil
        )
        #expect(try roundTrip(openQuota) == openQuota)
        #expect(openQuota.id == "Codex|weekly")
    }

    // MARK: - Claude Code JSONL

    @Test func claudeParsesAssistantUsageLines() {
        let lines = [
            #"{"timestamp":"2026-01-01T10:00:00Z","cwd":"/Users/jerin/my-app","requestId":"req-1","message":{"id":"msg-1","model":"test-model-x","usage":{"input_tokens":100,"output_tokens":50,"cache_read_input_tokens":1000,"cache_creation_input_tokens":20}}}"#,
            // A user line carries no message.usage and is skipped.
            #"{"timestamp":"2026-01-01T10:00:01Z","cwd":"/Users/jerin/my-app","message":{"role":"user","content":"hi"}}"#,
        ]
        let entries = UsageModule.parseClaudeCodeJSONL(lines)
        #expect(entries.count == 1)
        let entry = entries[0]
        #expect(entry.agent == .claudeCode)
        #expect(entry.project == "my-app")
        #expect(entry.model == "test-model-x")
        #expect(entry.tokens == TokenCounts(inputTokens: 100, outputTokens: 50, cacheReadTokens: 1000, cacheWriteTokens: 20))
        #expect(entry.dayUTC == "2026-01-01")
    }

    @Test func claudeDeduplicatesStreamingPartialsKeepingMaxTokens() {
        let lines = [
            #"{"timestamp":"2026-01-01T10:00:00Z","cwd":"/p/a","requestId":"req-1","message":{"id":"m1","model":"test-model-x","usage":{"input_tokens":100,"output_tokens":10}}}"#,
            #"{"timestamp":"2026-01-01T10:00:01Z","cwd":"/p/a","requestId":"req-1","message":{"id":"m1","model":"test-model-x","usage":{"input_tokens":100,"output_tokens":90}}}"#,
            // An out-of-order smaller partial must not replace the max.
            #"{"timestamp":"2026-01-01T10:00:02Z","cwd":"/p/a","requestId":"req-1","message":{"id":"m1","model":"test-model-x","usage":{"input_tokens":100,"output_tokens":40}}}"#,
            #"{"timestamp":"2026-01-01T10:00:03Z","cwd":"/p/a","requestId":"req-2","message":{"id":"m2","model":"test-model-x","usage":{"input_tokens":5,"output_tokens":5}}}"#,
        ]
        let entries = UsageModule.parseClaudeCodeJSONL(lines)
        #expect(entries.count == 2)
        #expect(entries[0].tokens.outputTokens == 90) // max kept for req-1
        #expect(entries[1].tokens.totalTokens == 10)  // req-2 untouched
    }

    @Test func claudeDeduplicatesByMessageIDWhenRequestIdMissing() {
        let lines = [
            #"{"timestamp":"2026-01-01T10:00:00Z","message":{"id":"msg-9","model":"m","usage":{"input_tokens":10,"output_tokens":1}}}"#,
            #"{"timestamp":"2026-01-01T10:00:01Z","message":{"id":"msg-9","model":"m","usage":{"input_tokens":10,"output_tokens":7}}}"#,
        ]
        let entries = UsageModule.parseClaudeCodeJSONL(lines)
        #expect(entries.count == 1)
        #expect(entries[0].tokens.outputTokens == 7)
        #expect(entries[0].project == "unknown") // no cwd on these lines
    }

    @Test func malformedLinesAreSkippedSilently() {
        let lines = [
            "",
            "not json at all",
            #"{"timestamp":"not-a-date","message":{"usage":{"input_tokens":1}}}"#,
            #"{"message":{"usage":{"input_tokens":1}}}"#, // no timestamp
            #"{"timestamp":"2026-01-01T10:00:00Z"}"#,     // no message
            // Fractional seconds parse; this is the only valid Claude line.
            #"{"timestamp":"2026-01-01T10:00:00.000Z","cwd":"/p/a","requestId":"r","message":{"model":"test-model-x","usage":{"input_tokens":3,"output_tokens":4}}}"#,
        ]
        #expect(UsageModule.parseClaudeCodeJSONL(lines).count == 1)
        #expect(UsageModule.parseCodexJSONL(lines).isEmpty)
        #expect(UsageModule.parseGeminiJSONL(lines).isEmpty)
    }

    // MARK: - Codex CLI JSONL

    @Test func codexParsesTopLevelUsageShape() {
        let lines = [
            #"{"timestamp":"2026-01-01T09:00:00Z","cwd":"/Users/jerin/codex-project","model":"test-model-x","usage":{"input_tokens":200,"output_tokens":60,"cached_input_tokens":800}}"#,
        ]
        let entries = UsageModule.parseCodexJSONL(lines)
        #expect(entries.count == 1)
        #expect(entries[0].agent == .codex)
        #expect(entries[0].project == "codex-project")
        #expect(entries[0].model == "test-model-x")
        #expect(entries[0].tokens == TokenCounts(inputTokens: 200, outputTokens: 60, cacheReadTokens: 800, cacheWriteTokens: 0))
    }

    @Test func codexParsesTokenCountPayloadAndTracksSessionContext() {
        let lines = [
            #"{"type":"session_meta","timestamp":"2026-01-01T08:00:00Z","payload":{"cwd":"/Users/jerin/session-proj","model":"test-model-x"}}"#,
            #"{"type":"event_msg","timestamp":"2026-01-01T09:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":300,"output_tokens":120,"cached_input_tokens":1500}}}}"#,
            #"{"type":"event_msg","timestamp":"2026-01-01T09:05:00Z","payload":{"type":"token_count","model":"test-model-y","info":{"last_token_usage":{"input_tokens":50,"output_tokens":10,"cached_input_tokens":0}}}}"#,
        ]
        let entries = UsageModule.parseCodexJSONL(lines)
        #expect(entries.count == 2)
        #expect(entries[0].project == "session-proj") // tracked from session_meta
        #expect(entries[0].model == "test-model-x")   // tracked
        #expect(entries[0].tokens.cacheReadTokens == 1500)
        #expect(entries[1].model == "test-model-y")   // payload.model wins
        #expect(entries[1].project == "session-proj") // cwd still tracked
    }

    // MARK: - Gemini CLI JSON / JSONL

    @Test func geminiParsesUsageMetadataShape() {
        let lines = [
            #"{"timestamp":"2026-01-01T11:00:00Z","cwd":"/Users/jerin/gem-proj","model":"test-model-x","usageMetadata":{"promptTokenCount":400,"candidatesTokenCount":150,"cachedContentTokenCount":2000}}"#,
            #"{"timestamp":"2026-01-01T11:05:00Z","modelVersion":"test-model-y","usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5}}"#,
        ]
        let entries = UsageModule.parseGeminiJSONL(lines)
        #expect(entries.count == 2)
        #expect(entries[0].agent == .geminiCLI)
        #expect(entries[0].project == "gem-proj")
        #expect(entries[0].tokens == TokenCounts(inputTokens: 400, outputTokens: 150, cacheReadTokens: 2000, cacheWriteTokens: 0))
        #expect(entries[1].model == "test-model-y") // modelVersion fallback
        #expect(entries[1].project == "unknown")
    }

    @Test func geminiParsesJSONArrayLines() {
        let arrayLine = #"[{"timestamp":"2026-01-01T11:00:00Z","model":"test-model-x","usageMetadata":{"promptTokenCount":1,"candidatesTokenCount":2}},{"timestamp":"2026-01-01T11:01:00Z","model":"test-model-x","usageMetadata":{"promptTokenCount":3,"candidatesTokenCount":4}}]"#
        let entries = UsageModule.parseGeminiJSONL([arrayLine])
        #expect(entries.count == 2)
        #expect(entries[0].tokens.inputTokens == 1)
        #expect(entries[1].tokens.outputTokens == 4)
    }

    // MARK: - Availability and missing directories

    @Test func missingDirectoriesYieldEmptySummaryAndNotInstalled() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let missing = temp.appendingPathComponent("does-not-exist", isDirectory: true)
        let module = UsageModule(
            sources: sources(claude: missing, codex: missing, gemini: missing, cursor: missing)
        )
        #expect(await module.availability() == .notInstalled)
        let summary = await module.sampleDetailed(now: now)
        #expect(summary.todayTokens == .zero)
        #expect(summary.todayCostUSD == 0)
        #expect(summary.sevenDayCostUSD == 0)
        #expect(summary.thirtyDayCostUSD == 0)
        #expect(summary.byDay.isEmpty)
        #expect(summary.byProject.isEmpty)
        #expect(summary.quotaWindows.isEmpty)
        #expect(summary.localTokens == 0)
        #expect(summary.cloudTokens == 0)
    }

    @Test func availabilityIsAvailableWhenAnySourceDirectoryExists() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let claude = temp.appendingPathComponent("claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let missing = temp.appendingPathComponent("missing", isDirectory: true)
        let module = UsageModule(
            sources: sources(claude: claude, codex: missing, gemini: missing, cursor: missing)
        )
        #expect(await module.availability() == .available)
    }

    // MARK: - Aggregation

    @Test func sampleDetailedAggregatesWindowsAndBuckets() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let lines = [
            // Today, project alpha: 1M input tokens.
            #"{"timestamp":"2026-01-01T10:00:00Z","cwd":"/p/alpha","requestId":"r1","message":{"model":"test-model-x","usage":{"input_tokens":1000000,"output_tokens":0}}}"#,
            // Today, project beta: 0.5M input tokens.
            #"{"timestamp":"2026-01-01T11:00:00Z","cwd":"/p/beta","requestId":"r2","message":{"model":"test-model-x","usage":{"input_tokens":500000,"output_tokens":0}}}"#,
            // Yesterday (inside 7 and 30 days): 2M.
            #"{"timestamp":"2025-12-31T10:00:00Z","cwd":"/p/alpha","requestId":"r3","message":{"model":"test-model-x","usage":{"input_tokens":2000000,"output_tokens":0}}}"#,
            // 10 days ago (inside 30 days only): 4M.
            #"{"timestamp":"2025-12-22T10:00:00Z","cwd":"/p/alpha","requestId":"r4","message":{"model":"test-model-x","usage":{"input_tokens":4000000,"output_tokens":0}}}"#,
            // 40 days ago (outside every window): 8M.
            #"{"timestamp":"2025-11-22T10:00:00Z","cwd":"/p/alpha","requestId":"r5","message":{"model":"test-model-x","usage":{"input_tokens":8000000,"output_tokens":0}}}"#,
        ]
        try write(lines.joined(separator: "\n"), named: "session.jsonl", in: temp)

        let module = UsageModule(sources: sources(claude: temp), pricingTable: testPricing)
        let summary = await module.sampleDetailed(now: now)

        // Windows: $1/M input with testPricing.
        #expect(summary.todayTokens.totalTokens == 1_500_000)
        #expect(abs(summary.todayCostUSD - 1.5) < 1e-9)
        #expect(abs(summary.sevenDayCostUSD - 3.5) < 1e-9)   // today + yesterday
        #expect(abs(summary.thirtyDayCostUSD - 7.5) < 1e-9)  // + 10 days ago
        #expect(summary.cloudTokens == 1_500_000)
        #expect(summary.localTokens == 0)

        // byDay: recent first, then project ascending within a day.
        #expect(summary.byDay.map(\.date) == ["2026-01-01", "2026-01-01", "2025-12-31", "2025-12-22", "2025-11-22"])
        #expect(summary.byDay[0].project == "alpha")
        #expect(summary.byDay[1].project == "beta")
        #expect(summary.byDay[0].agent == .claudeCode)

        // byProject: all time, highest cost first.
        #expect(summary.byProject.count == 2)
        #expect(summary.byProject[0].project == "alpha")
        #expect(summary.byProject[0].tokens.inputTokens == 15_000_000)
        #expect(abs(summary.byProject[0].estimatedCostUSD - 15.0) < 1e-9)
        #expect(summary.byProject[0].agents == [.claudeCode])
        #expect(summary.byProject[1].project == "beta")
        #expect(abs(summary.byProject[1].estimatedCostUSD - 0.5) < 1e-9)
    }

    @Test func customPricingTableOverridesDefaults() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let line = #"{"timestamp":"2026-01-01T10:00:00Z","cwd":"/p/alpha","requestId":"r1","message":{"model":"claude-sonnet-4-5","usage":{"input_tokens":1000000,"output_tokens":0}}}"#
        try write(line, named: "session.jsonl", in: temp)

        // Default table: claude-sonnet input is $3/M.
        let defaultModule = UsageModule(sources: sources(claude: temp))
        let defaultSummary = await defaultModule.sampleDetailed(now: now)
        #expect(abs(defaultSummary.todayCostUSD - 3.0) < 1e-9)

        // Custom override at $10/M changes the estimate.
        let override = [
            ModelPricing(
                modelPrefix: "claude-sonnet",
                inputPerMillionUSD: 10, outputPerMillionUSD: 0,
                cacheReadPerMillionUSD: 0, cacheWritePerMillionUSD: 0
            ),
        ]
        let customModule = UsageModule(sources: sources(claude: temp), pricingTable: override)
        let customSummary = await customModule.sampleDetailed(now: now)
        #expect(abs(customSummary.todayCostUSD - 10.0) < 1e-9)
    }

    // MARK: - Local vs cloud

    @Test func localCloudSplitAndEstimatedSavings() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        // Timestamp the fixture "today at 10:00 UTC" so sample() — which uses
        // the real clock — and sampleDetailed() agree on the today window.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let tenAM = try #require(calendar.date(bySettingHour: 10, minute: 0, second: 0, of: Date()))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: tenAM)
        // Today: 1M cloud input tokens at $1/M (testPricing).
        let line = #"{"timestamp":"\#(timestamp)","cwd":"/p/alpha","requestId":"r1","message":{"model":"test-model-x","usage":{"input_tokens":1000000,"output_tokens":0}}}"#
        try write(line, named: "session.jsonl", in: temp)

        let module = UsageModule(
            sources: sources(claude: temp),
            pricingTable: testPricing,
            localTokensProvider: { 2_000_000 },
            localSavingsRatePerMillionUSD: 3.0
        )
        let summary = await module.sampleDetailed()
        #expect(summary.localTokens == 2_000_000)
        #expect(summary.cloudTokens == 1_000_000)
        // 2M local tokens at $3/M avoided cost.
        #expect(abs(summary.estimatedLocalSavingsUSD - 6.0) < 1e-9)

        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "usage")
        #expect(snapshot.status == "ok")
        #expect(snapshot.summary.contains("tokens today"))
        #expect(
            Set(snapshot.metrics.keys)
                == ["todayTokens", "todayCostUSD", "sevenDayCostUSD", "thirtyDayCostUSD", "localSharePct", "estimatedLocalSavingsUSD"]
        )
        // Every metric is a typed number.
        #expect(snapshot.metrics.allSatisfy { _, value in
            if case .number = value { true } else { false }
        })
        // localSharePct = 2M / (2M + 1M) * 100 ≈ 66.67.
        let pct = try #require(snapshot.metrics["localSharePct"])
        guard case let .number(value) = pct else {
            Issue.record("localSharePct should be a number")
            return
        }
        #expect(abs(value - 66.6667) < 0.001)
        #expect(snapshot.metrics["estimatedLocalSavingsUSD"] == .number(6.0))
        #expect(snapshot.metrics["todayTokens"] == .number(1_000_000))
    }

    @Test func sampleWithNoDataStillReturnsSnapshot() async throws {
        let module = UsageModule(sources: sources())
        let snapshot = try await module.sample()
        #expect(snapshot.moduleID == "usage")
        #expect(snapshot.metrics["todayTokens"] == .number(0))
        #expect(snapshot.metrics["localSharePct"] == .number(0))
        #expect(snapshot.metrics["estimatedLocalSavingsUSD"] == .number(0))
    }

    // MARK: - Module metadata and the sync opt-in filter

    @Test func moduleMetadataMatchesArchitectureID() {
        let module = UsageModule(sources: sources())
        #expect(module.id == "usage")
        #expect(module.displayName == "Usage")
        #expect(module.sampleInterval == .seconds(60))
        #expect(module.actions.isEmpty)
        #expect(UsageModule.pricingConfigKey == "usage_pricing_v1")
        #expect(UsageModule.shareUsageConfigKey == "share_usage_with_devices")
    }

    @Test func filterForSyncStripsUsageUnlessOptedIn() async throws {
        let module = UsageModule(sources: sources())
        let usageSnapshot = try await module.sample()
        let other = ModuleSnapshot(
            moduleID: "localai",
            timestamp: now,
            status: "ok",
            summary: "stub",
            metrics: [:]
        )
        let snapshots = ["usage": usageSnapshot, "localai": other]
        #expect(Array(ModuleRegistry.filterForSync(snapshots).keys) == ["localai"])
        #expect(ModuleRegistry.filterForSync(snapshots, shareUsageWithDevices: true) == snapshots)
    }
}
