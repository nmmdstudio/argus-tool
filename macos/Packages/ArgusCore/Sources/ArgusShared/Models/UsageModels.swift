import Foundation

// MARK: - Usage models (Milestone 9)
//
// Shared between macOS and iOS (ArgusShared): plain Codable value types with
// zero AppKit imports. `UsageSummary` and its buckets are the wire shape the
// Usage panel and the optional sync payload use; `ModuleRegistry.filterForSync`
// strips the `usage` module unless the user opted in to sharing.

/// A coding agent whose local logs Argus can read for usage.
public enum CodingAgentKind: String, Sendable, Equatable, Codable, CaseIterable {
    case claudeCode = "Claude Code"
    case codex = "Codex"
    case cursor = "Cursor"
    case geminiCLI = "Gemini CLI"
    case localAI = "Local AI"
}

/// Token counts for one usage record. Cache reads/writes are tracked separately
/// because providers price them differently from plain input.
public struct TokenCounts: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int
    public var cacheWriteTokens: Int

    public init(inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, cacheWriteTokens: Int) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    public var totalTokens: Int {
        inputTokens + outputTokens + cacheReadTokens + cacheWriteTokens
    }

    public static let zero = TokenCounts(inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0)

    public static func + (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(
            inputTokens: lhs.inputTokens + rhs.inputTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            cacheReadTokens: lhs.cacheReadTokens + rhs.cacheReadTokens,
            cacheWriteTokens: lhs.cacheWriteTokens + rhs.cacheWriteTokens
        )
    }
}

/// List-price pricing for one model family, per million tokens (USD).
///
/// `modelPrefix` is matched case-insensitively against the model string a log
/// line reports; the longest matching prefix wins, so a table can carry both a
/// family fallback and specific tiers.
public struct ModelPricing: Sendable, Equatable, Codable {
    public let modelPrefix: String
    public let inputPerMillionUSD: Double
    public let outputPerMillionUSD: Double
    public let cacheReadPerMillionUSD: Double
    public let cacheWritePerMillionUSD: Double

    public init(
        modelPrefix: String,
        inputPerMillionUSD: Double,
        outputPerMillionUSD: Double,
        cacheReadPerMillionUSD: Double,
        cacheWritePerMillionUSD: Double
    ) {
        self.modelPrefix = modelPrefix
        self.inputPerMillionUSD = inputPerMillionUSD
        self.outputPerMillionUSD = outputPerMillionUSD
        self.cacheReadPerMillionUSD = cacheReadPerMillionUSD
        self.cacheWritePerMillionUSD = cacheWritePerMillionUSD
    }

    /// Estimated cost of `tokens` at this pricing, in USD.
    public func costUSD(for tokens: TokenCounts) -> Double {
        (Double(tokens.inputTokens) * inputPerMillionUSD
            + Double(tokens.outputTokens) * outputPerMillionUSD
            + Double(tokens.cacheReadTokens) * cacheReadPerMillionUSD
            + Double(tokens.cacheWriteTokens) * cacheWritePerMillionUSD) / 1_000_000
    }

    /// Public list prices (USD per million tokens) for the agent families
    /// Argus reads logs from. Estimates only — the user can override the whole
    /// table (see `UsageModule.pricingConfigKey`).
    public static let defaults: [ModelPricing] = [
        // Anthropic — Claude Sonnet / Opus / Haiku.
        ModelPricing(
            modelPrefix: "claude-sonnet",
            inputPerMillionUSD: 3.0,
            outputPerMillionUSD: 15.0,
            cacheReadPerMillionUSD: 0.30,
            cacheWritePerMillionUSD: 3.75
        ),
        ModelPricing(
            modelPrefix: "claude-opus",
            inputPerMillionUSD: 15.0,
            outputPerMillionUSD: 75.0,
            cacheReadPerMillionUSD: 1.50,
            cacheWritePerMillionUSD: 18.75
        ),
        ModelPricing(
            modelPrefix: "claude-haiku",
            inputPerMillionUSD: 1.0,
            outputPerMillionUSD: 5.0,
            cacheReadPerMillionUSD: 0.10,
            cacheWritePerMillionUSD: 1.25
        ),
        // OpenAI — GPT-5 / o3 / Codex.
        ModelPricing(
            modelPrefix: "gpt-5",
            inputPerMillionUSD: 1.25,
            outputPerMillionUSD: 10.0,
            cacheReadPerMillionUSD: 0.125,
            cacheWritePerMillionUSD: 0
        ),
        ModelPricing(
            modelPrefix: "o3",
            inputPerMillionUSD: 2.0,
            outputPerMillionUSD: 8.0,
            cacheReadPerMillionUSD: 0.50,
            cacheWritePerMillionUSD: 0
        ),
        ModelPricing(
            modelPrefix: "codex",
            inputPerMillionUSD: 1.25,
            outputPerMillionUSD: 10.0,
            cacheReadPerMillionUSD: 0.125,
            cacheWritePerMillionUSD: 0
        ),
        // Google — Gemini Pro / Flash.
        ModelPricing(
            modelPrefix: "gemini-2.5-pro",
            inputPerMillionUSD: 1.25,
            outputPerMillionUSD: 10.0,
            cacheReadPerMillionUSD: 0.31,
            cacheWritePerMillionUSD: 0
        ),
        ModelPricing(
            modelPrefix: "gemini-2.5-flash",
            inputPerMillionUSD: 0.30,
            outputPerMillionUSD: 2.50,
            cacheReadPerMillionUSD: 0.075,
            cacheWritePerMillionUSD: 0
        ),
    ]

    /// The entry whose lowercase `modelPrefix` is the longest prefix of
    /// `model`, or nil when nothing matches.
    public static func resolve(model: String, in table: [ModelPricing]) -> ModelPricing? {
        let lowered = model.lowercased()
        return table
            .filter { lowered.hasPrefix($0.modelPrefix.lowercased()) }
            .max { $0.modelPrefix.count < $1.modelPrefix.count }
    }
}

/// One day's usage for one (agent, project, model) combination.
public struct DailyUsageBucket: Identifiable, Sendable, Equatable, Codable {
    /// `"<date>|<agent>|<project>|<model>"` — stable across samples.
    public let id: String
    /// UTC calendar day, `YYYY-MM-DD`.
    public let date: String
    public let agent: CodingAgentKind
    public let project: String
    public let model: String
    public let tokens: TokenCounts
    public let estimatedCostUSD: Double

    public init(
        id: String,
        date: String,
        agent: CodingAgentKind,
        project: String,
        model: String,
        tokens: TokenCounts,
        estimatedCostUSD: Double
    ) {
        self.id = id
        self.date = date
        self.agent = agent
        self.project = project
        self.model = model
        self.tokens = tokens
        self.estimatedCostUSD = estimatedCostUSD
    }
}

/// All-time usage rolled up per project.
public struct ProjectUsageSummary: Identifiable, Sendable, Equatable, Codable {
    /// The project name (path basename); also the identity.
    public let id: String
    public let project: String
    public let tokens: TokenCounts
    public let estimatedCostUSD: Double
    /// Agents seen in this project, sorted by raw value.
    public let agents: [CodingAgentKind]

    public init(
        id: String,
        project: String,
        tokens: TokenCounts,
        estimatedCostUSD: Double,
        agents: [CodingAgentKind]
    ) {
        self.id = id
        self.project = project
        self.tokens = tokens
        self.estimatedCostUSD = estimatedCostUSD
        self.agents = agents
    }
}

/// One provider quota window (e.g. "5h limit", "weekly limit").
///
/// The offline module leaves `quotaWindows` empty — quotas need a provider
/// API — but the shape is part of the shared wire contract.
public struct QuotaWindowStatus: Identifiable, Sendable, Equatable, Codable {
    /// `"<agent>|<windowLabel>"` — stable across samples.
    public let id: String
    public let agent: CodingAgentKind
    public let windowLabel: String
    public let tokensUsed: Int
    public let tokensLimit: Int?
    public let resetsAt: Date?

    public init(
        id: String,
        agent: CodingAgentKind,
        windowLabel: String,
        tokensUsed: Int,
        tokensLimit: Int?,
        resetsAt: Date?
    ) {
        self.id = id
        self.agent = agent
        self.windowLabel = windowLabel
        self.tokensUsed = tokensUsed
        self.tokensLimit = tokensLimit
        self.resetsAt = resetsAt
    }
}

/// A point-in-time rollup of everything the usage module knows.
///
/// Window semantics: `todayTokens`, `todayCostUSD`, `localTokens`,
/// `cloudTokens` and `estimatedLocalSavingsUSD` all refer to the current UTC
/// day; `sevenDayCostUSD` / `thirtyDayCostUSD` cover the last 7 / 30 UTC days
/// including today; `byDay` and `byProject` aggregate every parsed log entry.
/// `localTokens` comes from the host's local-AI provider (same UTC day);
/// `cloudTokens` is today's cloud-agent total from the parsed logs.
public struct UsageSummary: Sendable, Equatable, Codable {
    public let timestamp: Date
    public let todayTokens: TokenCounts
    public let todayCostUSD: Double
    public let sevenDayCostUSD: Double
    public let thirtyDayCostUSD: Double
    public let localTokens: Int
    public let cloudTokens: Int
    public let estimatedLocalSavingsUSD: Double
    /// Recent first, then agent/project/model ascending.
    public let byDay: [DailyUsageBucket]
    /// Highest estimated cost first, then project name ascending.
    public let byProject: [ProjectUsageSummary]
    public let quotaWindows: [QuotaWindowStatus]

    public init(
        timestamp: Date,
        todayTokens: TokenCounts,
        todayCostUSD: Double,
        sevenDayCostUSD: Double,
        thirtyDayCostUSD: Double,
        localTokens: Int,
        cloudTokens: Int,
        estimatedLocalSavingsUSD: Double,
        byDay: [DailyUsageBucket],
        byProject: [ProjectUsageSummary],
        quotaWindows: [QuotaWindowStatus]
    ) {
        self.timestamp = timestamp
        self.todayTokens = todayTokens
        self.todayCostUSD = todayCostUSD
        self.sevenDayCostUSD = sevenDayCostUSD
        self.thirtyDayCostUSD = thirtyDayCostUSD
        self.localTokens = localTokens
        self.cloudTokens = cloudTokens
        self.estimatedLocalSavingsUSD = estimatedLocalSavingsUSD
        self.byDay = byDay
        self.byProject = byProject
        self.quotaWindows = quotaWindows
    }
}
