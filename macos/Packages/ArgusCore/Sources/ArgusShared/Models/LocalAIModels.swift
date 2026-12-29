import Foundation

// Milestone 9 — `localai` module models (ADR-0007, `ARCHITECTURE.md` §10).
//
// Shared shape for the Local AI section on macOS and iOS (and mirrored on
// Windows): which engines are reachable, what is resident, how fast they
// decode, and what is holding them back. Everything here is a value type —
// snapshots are copied, cached, and encoded to sync frames without aliasing.
// Zero AppKit/AppUI imports; Foundation only.

/// One local inference engine Argus watches (Ollama, llama.cpp, LM Studio,
/// MLX, vLLM). Raw values are cross-platform wire strings.
public enum LocalAIEngineKind: String, Sendable, Equatable, Codable, CaseIterable {
    case ollama = "Ollama"
    case llamaCpp = "llama.cpp"
    case lmStudio = "LM Studio"
    case mlx = "MLX"
    case vllm = "vLLM"
}

/// What is holding a local engine back right now. Classified from resident
/// models, thermals, and memory pressure by `LocalAIModule.classifyBottleneck`.
public enum LocalAIBottleneck: String, Sendable, Equatable, Codable {
    case none
    case vramSpill
    case cpuOffload
    case thermal
    case paging

    /// Factual one-liner for the bottleneck line in the UI (SYSTEM.md §5:
    /// state facts, not feelings).
    public var description: String {
        switch self {
        case .none: "Compute bound"
        case .vramSpill: "VRAM spill to system memory"
        case .cpuOffload: "CPU offload active"
        case .thermal: "Thermal throttling"
        case .paging: "Memory paging"
        }
    }
}

/// One model currently resident in an engine's memory (Ollama `/api/ps`,
/// llama.cpp `/slots`; `/v1/models` fills name/engine only).
public struct LocalAIResidentModel: Identifiable, Sendable, Equatable, Codable {
    /// Stable identity: `<endpoint>/<name>` (each engine has one endpoint).
    public let id: String
    public let name: String
    /// Quantization label, e.g. "Q4_K_M" (mono in UI — SYSTEM.md §2.3).
    public let quant: String?
    public let sizeBytes: UInt64
    /// Bytes held in VRAM; nil when the engine does not report it.
    public let vramBytes: UInt64?
    public let contextLength: Int?
    public let contextUsed: Int?
    public let engine: LocalAIEngineKind

    public init(
        id: String,
        name: String,
        quant: String?,
        sizeBytes: UInt64,
        vramBytes: UInt64?,
        contextLength: Int?,
        contextUsed: Int?,
        engine: LocalAIEngineKind
    ) {
        self.id = id
        self.name = name
        self.quant = quant
        self.sizeBytes = sizeBytes
        self.vramBytes = vramBytes
        self.contextLength = contextLength
        self.contextUsed = contextUsed
        self.engine = engine
    }
}

/// Point-in-time status of one engine: reachability, resident models, and
/// the rates that engine exposes live. `tokensPerJoule` is reserved for the
/// energy metrics pass — nil today.
public struct LocalAIEngineStatus: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let engine: LocalAIEngineKind
    public let endpoint: String
    public let isReachable: Bool
    public let models: [LocalAIResidentModel]
    public let decodeTokPerSec: Double?
    public let prefillTokPerSec: Double?
    public let ttftMs: Double?
    public let promptCacheHitRatio: Double?
    public let tokensPerJoule: Double?
    public let bottleneck: LocalAIBottleneck

    public init(
        id: String,
        engine: LocalAIEngineKind,
        endpoint: String,
        isReachable: Bool,
        models: [LocalAIResidentModel],
        decodeTokPerSec: Double?,
        prefillTokPerSec: Double?,
        ttftMs: Double?,
        promptCacheHitRatio: Double?,
        tokensPerJoule: Double?,
        bottleneck: LocalAIBottleneck
    ) {
        self.id = id
        self.engine = engine
        self.endpoint = endpoint
        self.isReachable = isReachable
        self.models = models
        self.decodeTokPerSec = decodeTokPerSec
        self.prefillTokPerSec = prefillTokPerSec
        self.ttftMs = ttftMs
        self.promptCacheHitRatio = promptCacheHitRatio
        self.tokensPerJoule = tokensPerJoule
        self.bottleneck = bottleneck
    }
}

/// One recorded speed test (`Run Speed Test`), persisted in the speed-test
/// history under `LocalAIModule.speedTestConfigKey` and shown in the UI.
public struct LocalAISpeedTestResult: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let engine: LocalAIEngineKind
    public let model: String
    public let machineName: String
    public let decodeTokPerSec: Double
    public let prefillTokPerSec: Double
    public let ttftMs: Double
    public let promptTokens: Int
    public let outputTokens: Int

    public init(
        id: UUID,
        timestamp: Date,
        engine: LocalAIEngineKind,
        model: String,
        machineName: String,
        decodeTokPerSec: Double,
        prefillTokPerSec: Double,
        ttftMs: Double,
        promptTokens: Int,
        outputTokens: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.engine = engine
        self.model = model
        self.machineName = machineName
        self.decodeTokPerSec = decodeTokPerSec
        self.prefillTokPerSec = prefillTokPerSec
        self.ttftMs = ttftMs
        self.promptTokens = promptTokens
        self.outputTokens = outputTokens
    }
}

/// One reading of every engine, produced by `LocalAIModule.sampleDetailed`.
public struct LocalAISnapshot: Sendable, Equatable, Codable {
    public let timestamp: Date
    /// All engines, in `LocalAIEngineKind.allCases` order — including the
    /// unreachable ones (their `isReachable` is false).
    public let engines: [LocalAIEngineStatus]
    /// Decode rate of the primary engine (first with a live or last-tested
    /// decode rate); nil when nothing is running.
    public let primaryDecodeTokPerSec: Double?
    public let totalVramBytes: UInt64
    public let activeModelCount: Int
    /// Bottleneck sentence, nil when the system is healthy and compute-bound.
    public let bottleneckSummary: String?

    public init(
        timestamp: Date,
        engines: [LocalAIEngineStatus],
        primaryDecodeTokPerSec: Double?,
        totalVramBytes: UInt64,
        activeModelCount: Int,
        bottleneckSummary: String?
    ) {
        self.timestamp = timestamp
        self.engines = engines
        self.primaryDecodeTokPerSec = primaryDecodeTokPerSec
        self.totalVramBytes = totalVramBytes
        self.activeModelCount = activeModelCount
        self.bottleneckSummary = bottleneckSummary
    }
}
