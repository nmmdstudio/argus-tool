import ArgusShared
import Foundation

/// One parsed usage record, before aggregation into `UsageSummary` buckets.
public struct UsageEntry: Sendable, Equatable {
    public let timestamp: Date
    public let agent: CodingAgentKind
    public let project: String
    public let model: String
    public let tokens: TokenCounts

    public init(
        timestamp: Date,
        agent: CodingAgentKind,
        project: String,
        model: String,
        tokens: TokenCounts
    ) {
        self.timestamp = timestamp
        self.agent = agent
        self.project = project
        self.model = model
        self.tokens = tokens
    }

    /// UTC calendar day of `timestamp`, `YYYY-MM-DD`.
    public var dayUTC: String { UsageModule.dayString(for: timestamp) }
}

/// Milestone 9 `usage` module (ADR-0007, `ARCHITECTURE.md` §10).
///
/// Strictly offline-first and read-only: the module reads the local JSONL/JSON
/// logs that ccusage-compatible agents write — Claude Code
/// (`~/.claude/projects`), Codex CLI (`~/.codex/sessions`) and Gemini CLI
/// (`~/.gemini`) — and never makes a network call. Missing directories and
/// malformed lines are skipped silently; a log line that cannot be understood
/// simply contributes nothing.
///
/// Usage logs never leave the device by default: `ModuleRegistry.filterForSync`
/// strips the `usage` module from sync frames unless the user set
/// ``shareUsageConfigKey``.
public final class UsageModule: WorkstationModule, Sendable {

    /// Where the agent logs live. All four default to the standard per-user
    /// locations; pass `nil` (or nonexistent paths) for agents that are not
    /// installed — they are skipped silently.
    public struct Sources: Sendable, Equatable {
        public var claudeProjectsDirectory: URL?
        public var codexSessionsDirectory: URL?
        public var geminiDirectory: URL?
        /// Reserved for a Cursor log parser; read for availability only.
        public var cursorDirectory: URL?

        public init(
            claudeProjectsDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/projects", isDirectory: true),
            codexSessionsDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex/sessions", isDirectory: true),
            geminiDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini", isDirectory: true),
            cursorDirectory: URL? = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".cursor", isDirectory: true)
        ) {
            self.claudeProjectsDirectory = claudeProjectsDirectory
            self.codexSessionsDirectory = codexSessionsDirectory
            self.geminiDirectory = geminiDirectory
            self.cursorDirectory = cursorDirectory
        }

        /// The standard per-user locations.
        public static var standard: Sources { Sources() }
    }

    public let id = "usage"
    public let displayName = "Usage"
    public let sampleInterval = Duration.seconds(60)
    public let actions: [ModuleActionDescriptor] = []

    /// Config key under which a host stores a custom pricing table override.
    public static let pricingConfigKey = "usage_pricing_v1"
    /// Config key for the "Share usage with my devices" opt-in.
    public static let shareUsageConfigKey = "share_usage_with_devices"

    private let sources: Sources
    private let pricingTable: [ModelPricing]
    /// Reports how many tokens local AI engines processed today (UTC); nil
    /// when no local engine is installed.
    private let localTokensProvider: (@Sendable () async -> Int)?
    /// Assumed USD cost per million tokens when the same work runs locally.
    private let localSavingsRatePerMillionUSD: Double

    public init(
        sources: Sources = .standard,
        pricingTable: [ModelPricing] = ModelPricing.defaults,
        localTokensProvider: (@Sendable () async -> Int)? = nil,
        localSavingsRatePerMillionUSD: Double = 3.0
    ) {
        self.sources = sources
        self.pricingTable = pricingTable
        self.localTokensProvider = localTokensProvider
        self.localSavingsRatePerMillionUSD = localSavingsRatePerMillionUSD
    }

    // MARK: - WorkstationModule

    /// `.available` when any source directory exists, else `.notInstalled`.
    public func availability() async -> ModuleAvailability {
        let manager = FileManager.default
        let directories = [
            sources.claudeProjectsDirectory,
            sources.codexSessionsDirectory,
            sources.geminiDirectory,
            sources.cursorDirectory,
        ].compactMap { $0 }
        for directory in directories {
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return .available
            }
        }
        return .notInstalled
    }

    /// The full rollup: every parsed log entry aggregated into day and project
    /// buckets, plus today's local-vs-cloud split.
    public func sampleDetailed(now: Date = .now) async -> UsageSummary {
        var entries: [UsageEntry] = []
        for file in Self.files(under: sources.claudeProjectsDirectory, extensions: ["jsonl"]) {
            entries.append(contentsOf: Self.parseClaudeCodeJSONL(Self.readLines(at: file)))
        }
        for file in Self.files(under: sources.codexSessionsDirectory, extensions: ["jsonl"]) {
            entries.append(contentsOf: Self.parseCodexJSONL(Self.readLines(at: file)))
        }
        for file in Self.files(under: sources.geminiDirectory, extensions: ["json", "jsonl"]) {
            entries.append(contentsOf: Self.parseGeminiJSONL(Self.readLines(at: file)))
        }
        let localTokens = await localTokensProvider?() ?? 0
        return Self.summarize(
            entries: entries,
            localTokens: localTokens,
            now: now,
            pricingTable: pricingTable,
            localSavingsRatePerMillionUSD: localSavingsRatePerMillionUSD
        )
    }

    /// The collector-bus snapshot: today's headline numbers as typed metrics.
    public func sample() async throws -> ModuleSnapshot {
        let summary = await sampleDetailed()
        let denominator = summary.localTokens + summary.cloudTokens
        let localSharePct = denominator > 0
            ? Double(summary.localTokens) / Double(denominator) * 100
            : 0
        let line = String(
            format: "%d tokens today · $%.2f today · %.0f%% local",
            summary.todayTokens.totalTokens,
            summary.todayCostUSD,
            localSharePct
        )
        return ModuleSnapshot(
            moduleID: id,
            timestamp: summary.timestamp,
            status: "ok",
            summary: line,
            metrics: [
                "todayTokens": .number(Double(summary.todayTokens.totalTokens)),
                "todayCostUSD": .number(summary.todayCostUSD),
                "sevenDayCostUSD": .number(summary.sevenDayCostUSD),
                "thirtyDayCostUSD": .number(summary.thirtyDayCostUSD),
                "localSharePct": .number(localSharePct),
                "estimatedLocalSavingsUSD": .number(summary.estimatedLocalSavingsUSD),
            ]
        )
    }

    // MARK: - Pricing table persistence

    /// Encodes a pricing table for storage under ``pricingConfigKey``.
    public func encodePricing(_ table: [ModelPricing]) throws -> String {
        String(decoding: try JSONEncoder().encode(table), as: UTF8.self)
    }

    /// Decodes a table previously written by ``encodePricing(_:)``.
    /// Throws on malformed JSON — callers fall back to `ModelPricing.defaults`.
    public func decodePricing(_ json: String) throws -> [ModelPricing] {
        try JSONDecoder().decode([ModelPricing].self, from: Data(json.utf8))
    }

    // MARK: - Claude Code JSONL

    /// Parses Claude Code `~/.claude/projects/**/*.jsonl` lines (ccusage
    /// shape): `timestamp`, `cwd`, `message.model` and
    /// `message.usage.{input_tokens, output_tokens, cache_read_input_tokens,
    /// cache_creation_input_tokens}`.
    ///
    /// Streaming assistants rewrite the same line with growing totals, so
    /// entries are deduplicated by `requestId` (falling back to `message.id`),
    /// keeping the entry with the largest `totalTokens` per id — partials
    /// never double-count. Lines without a usable `message.usage`, timestamp
    /// or JSON are skipped silently.
    public static func parseClaudeCodeJSONL(_ lines: [String]) -> [UsageEntry] {
        let formatter = makeISO8601Formatter()
        var entriesByID: [String: UsageEntry] = [:]
        var order: [String] = []
        var anonymous: [UsageEntry] = []

        for line in lines {
            guard let json = jsonObject(line),
                  let message = json["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let timestamp = parseTimestamp(json["timestamp"] as? String, formatter: formatter)
            else { continue }

            let entry = UsageEntry(
                timestamp: timestamp,
                agent: .claudeCode,
                project: projectName(from: json["cwd"] as? String),
                model: message["model"] as? String ?? "unknown",
                tokens: TokenCounts(
                    inputTokens: int(usage["input_tokens"]),
                    outputTokens: int(usage["output_tokens"]),
                    cacheReadTokens: int(usage["cache_read_input_tokens"]),
                    cacheWriteTokens: int(usage["cache_creation_input_tokens"])
                )
            )
            let entryID = (json["requestId"] as? String) ?? (message["id"] as? String)
            guard let entryID else {
                anonymous.append(entry)
                continue
            }
            if let existing = entriesByID[entryID] {
                if entry.tokens.totalTokens > existing.tokens.totalTokens {
                    entriesByID[entryID] = entry
                }
            } else {
                entriesByID[entryID] = entry
                order.append(entryID)
            }
        }
        return order.compactMap { entriesByID[$0] } + anonymous
    }

    // MARK: - Codex CLI JSONL

    /// Parses Codex CLI `~/.codex/sessions/**/*.jsonl` lines. Usage appears
    /// either as a top-level `usage` object or as
    /// `payload.info.last_token_usage` on `token_count` events; `cwd` and
    /// `model` are tracked from earlier lines (e.g. `session_meta`) when a
    /// usage line does not repeat them. `cached_input_tokens` maps to cache
    /// reads; Codex reports no separate cache writes.
    public static func parseCodexJSONL(_ lines: [String]) -> [UsageEntry] {
        let formatter = makeISO8601Formatter()
        var entries: [UsageEntry] = []
        var lastCwd: String?
        var lastModel: String?

        for line in lines {
            guard let json = jsonObject(line) else { continue }
            let payload = json["payload"] as? [String: Any]

            if let cwd = (json["cwd"] as? String) ?? (payload?["cwd"] as? String) {
                lastCwd = cwd
            }
            if let model = (json["model"] as? String) ?? (payload?["model"] as? String) {
                lastModel = model
            }

            let usage = (json["usage"] as? [String: Any])
                ?? ((payload?["info"] as? [String: Any])?["last_token_usage"] as? [String: Any])
            guard let usage,
                  let timestamp = parseTimestamp(json["timestamp"] as? String, formatter: formatter)
            else { continue }

            entries.append(UsageEntry(
                timestamp: timestamp,
                agent: .codex,
                project: projectName(from: lastCwd),
                model: lastModel ?? "unknown",
                tokens: TokenCounts(
                    inputTokens: int(usage["input_tokens"]),
                    outputTokens: int(usage["output_tokens"]),
                    cacheReadTokens: int(usage["cached_input_tokens"]),
                    cacheWriteTokens: 0
                )
            ))
        }
        return entries
    }

    // MARK: - Gemini CLI JSON / JSONL

    /// Parses Gemini CLI logs: `usageMetadata.{promptTokenCount,
    /// candidatesTokenCount, cachedContentTokenCount}` plus `model` (or
    /// `modelVersion`). Accepts both JSONL lines and a single line holding a
    /// JSON array of response objects. `cachedContentTokenCount` maps to cache
    /// reads; Gemini reports no separate cache writes.
    public static func parseGeminiJSONL(_ lines: [String]) -> [UsageEntry] {
        let formatter = makeISO8601Formatter()
        var entries: [UsageEntry] = []

        func appendEntry(from json: [String: Any]) {
            guard let usage = json["usageMetadata"] as? [String: Any],
                  let timestamp = parseTimestamp(json["timestamp"] as? String, formatter: formatter)
            else { return }
            entries.append(UsageEntry(
                timestamp: timestamp,
                agent: .geminiCLI,
                project: projectName(from: json["cwd"] as? String),
                model: (json["model"] as? String)
                    ?? (json["modelVersion"] as? String)
                    ?? "unknown",
                tokens: TokenCounts(
                    inputTokens: int(usage["promptTokenCount"]),
                    outputTokens: int(usage["candidatesTokenCount"]),
                    cacheReadTokens: int(usage["cachedContentTokenCount"]),
                    cacheWriteTokens: 0
                )
            ))
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("["),
               let data = trimmed.data(using: .utf8),
               let array = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                for object in array {
                    appendEntry(from: object)
                }
                continue
            }
            if let json = jsonObject(trimmed) {
                appendEntry(from: json)
            }
        }
        return entries
    }

    // MARK: - Aggregation

    private static func summarize(
        entries: [UsageEntry],
        localTokens: Int,
        now: Date,
        pricingTable: [ModelPricing],
        localSavingsRatePerMillionUSD: Double
    ) -> UsageSummary {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utcTimeZone
        let startOfToday = calendar.startOfDay(for: now)
        // Last N UTC days including today.
        let sevenDayCutoff = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        let thirtyDayCutoff = calendar.date(byAdding: .day, value: -29, to: startOfToday) ?? startOfToday

        func cost(of entry: UsageEntry) -> Double {
            ModelPricing.resolve(model: entry.model, in: pricingTable)?.costUSD(for: entry.tokens) ?? 0
        }

        let todays = entries.filter { $0.timestamp >= startOfToday }
        let todayTokens = todays.reduce(TokenCounts.zero) { $0 + $1.tokens }
        let todayCostUSD = todays.reduce(0.0) { $0 + cost(of: $1) }
        let sevenDayCostUSD = entries
            .filter { $0.timestamp >= sevenDayCutoff }
            .reduce(0.0) { $0 + cost(of: $1) }
        let thirtyDayCostUSD = entries
            .filter { $0.timestamp >= thirtyDayCutoff }
            .reduce(0.0) { $0 + cost(of: $1) }

        var dayBuckets: [String: DailyUsageBucket] = [:]
        for entry in entries {
            let key = "\(entry.dayUTC)|\(entry.agent.rawValue)|\(entry.project)|\(entry.model)"
            let tokens = (dayBuckets[key]?.tokens ?? .zero) + entry.tokens
            dayBuckets[key] = DailyUsageBucket(
                id: key,
                date: entry.dayUTC,
                agent: entry.agent,
                project: entry.project,
                model: entry.model,
                tokens: tokens,
                estimatedCostUSD: ModelPricing.resolve(model: entry.model, in: pricingTable)?
                    .costUSD(for: tokens) ?? 0
            )
        }
        let byDay = dayBuckets.values.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            if lhs.agent.rawValue != rhs.agent.rawValue { return lhs.agent.rawValue < rhs.agent.rawValue }
            if lhs.project != rhs.project { return lhs.project < rhs.project }
            return lhs.model < rhs.model
        }

        var projectTokens: [String: TokenCounts] = [:]
        var projectCost: [String: Double] = [:]
        var projectAgents: [String: [CodingAgentKind]] = [:]
        for entry in entries {
            projectTokens[entry.project] = (projectTokens[entry.project] ?? .zero) + entry.tokens
            projectCost[entry.project] = (projectCost[entry.project] ?? 0) + cost(of: entry)
            var agents = projectAgents[entry.project] ?? []
            if !agents.contains(entry.agent) {
                agents.append(entry.agent)
            }
            projectAgents[entry.project] = agents
        }
        let byProject = projectTokens.map { project, tokens in
            ProjectUsageSummary(
                id: project,
                project: project,
                tokens: tokens,
                estimatedCostUSD: projectCost[project] ?? 0,
                agents: (projectAgents[project] ?? []).sorted { $0.rawValue < $1.rawValue }
            )
        }.sorted { lhs, rhs in
            if lhs.estimatedCostUSD != rhs.estimatedCostUSD {
                return lhs.estimatedCostUSD > rhs.estimatedCostUSD
            }
            return lhs.project < rhs.project
        }

        let cloudTokens = todayTokens.totalTokens
        return UsageSummary(
            timestamp: now,
            todayTokens: todayTokens,
            todayCostUSD: todayCostUSD,
            sevenDayCostUSD: sevenDayCostUSD,
            thirtyDayCostUSD: thirtyDayCostUSD,
            localTokens: localTokens,
            cloudTokens: cloudTokens,
            estimatedLocalSavingsUSD: Double(localTokens) / 1_000_000 * localSavingsRatePerMillionUSD,
            byDay: byDay,
            byProject: byProject,
            // No offline quota source yet; the shape is part of the wire contract.
            quotaWindows: []
        )
    }

    // MARK: - File reading (never throws; missing/unreadable means "no data")

    private static func files(under directory: URL?, extensions: Set<String>) -> [URL] {
        guard let directory,
              let enumerator = FileManager.default.enumerator(
                  at: directory,
                  includingPropertiesForKeys: nil
              )
        else { return [] }
        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            if extensions.contains(fileURL.pathExtension.lowercased()) {
                urls.append(fileURL)
            }
        }
        return urls.sorted { $0.path < $1.path }
    }

    private static func readLines(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        // Replacing malformed UTF-8 instead of failing keeps one bad byte from
        // hiding the rest of the file.
        return String(decoding: data, as: UTF8.self).components(separatedBy: .newlines)
    }

    // MARK: - Parsing helpers

    /// UTC day `YYYY-MM-DD` for a date.
    static func dayString(for date: Date) -> String {
        var style = Date.ISO8601FormatStyle().year().month().day()
        style.timeZone = utcTimeZone
        return date.formatted(style)
    }

    /// `TimeZone(secondsFromGMT: 0)` cannot fail; the force unwrap states a
    /// constant invariant, not an optional external input.
    private static let utcTimeZone = TimeZone(secondsFromGMT: 0)!

    private static func makeISO8601Formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    /// Parses ISO-8601 with or without fractional seconds; nil when the string
    /// is missing or not a date.
    private static func parseTimestamp(_ string: String?, formatter: ISO8601DateFormatter) -> Date? {
        guard let string else { return nil }
        if let date = formatter.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    private static func jsonObject(_ line: String) -> [String: Any]? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func int(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? 0
    }

    /// Project name from a `cwd` path: its last path component, `"unknown"`
    /// when the line carries no usable cwd.
    private static func projectName(from cwd: String?) -> String {
        guard let cwd, !cwd.isEmpty else { return "unknown" }
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? "unknown" : name
    }
}
