import ArgusShared
import Foundation

// Milestone 9 — the `localai` workstation module (ADR-0007, `ARCHITECTURE.md`
// §10). Talks to local inference engines over their own HTTP APIs only —
// zero SDKs, zero web UI scraping. Everything that touches an engine goes
// through the `LocalAIHTTPClient` seam so tests run against pinned fixtures
// instead of a live network.

/// Transport seam for engine HTTP calls: one GET, one POST, status included
/// so callers decide what "reachable" means instead of the client throwing
/// on non-2xx.
public protocol LocalAIHTTPClient: Sendable {
    func get(url: URL) async throws -> (Data, Int)
    func post(url: URL, body: Data) async throws -> (Data, Int)
}

/// `URLSession`-backed client. Local engines answer fast or not at all, so
/// the timeout is 1.5 s — never long enough to stall the 2 s sample cadence.
public struct URLSessionLocalAIHTTPClient: LocalAIHTTPClient {
    public let timeoutInterval: TimeInterval

    public init(timeoutInterval: TimeInterval = 1.5) {
        self.timeoutInterval = timeoutInterval
    }

    public func get(url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        return try await execute(request)
    }

    public func post(url: URL, body: Data) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return try await execute(request)
    }

    private func execute(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}

/// Default local engine endpoints (localhost only — AGENTS.md: offline-first,
/// nothing leaves the device).
public struct LocalAIEndpoints: Sendable, Equatable {
    public var ollama: URL
    public var llamaCpp: URL
    public var lmStudio: URL
    public var mlx: URL
    public var vllm: URL

    /// Default local roots: Ollama `:11434`, llama.cpp `:8080`,
    /// LM Studio `:1234`, MLX `:8081`, vLLM `:8000`.
    public init() {
        self.ollama = Self.localhost(11434)
        self.llamaCpp = Self.localhost(8080)
        self.lmStudio = Self.localhost(1234)
        self.mlx = Self.localhost(8081)
        self.vllm = Self.localhost(8000)
    }

    public init(ollama: URL, llamaCpp: URL, lmStudio: URL, mlx: URL, vllm: URL) {
        self.ollama = ollama
        self.llamaCpp = llamaCpp
        self.lmStudio = lmStudio
        self.mlx = mlx
        self.vllm = vllm
    }

    public func url(for engine: LocalAIEngineKind) -> URL {
        switch engine {
        case .ollama: ollama
        case .llamaCpp: llamaCpp
        case .lmStudio: lmStudio
        case .mlx: mlx
        case .vllm: vllm
        }
    }

    /// The literals below are fixed ASCII `http://127.0.0.1:<port>` strings,
    /// which are always valid — the invariant is stated here so the unwrap
    /// is deliberate.
    private static func localhost(_ port: UInt16) -> URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }
}

/// Errors the module surfaces to the Local AI section and its actions.
public enum LocalAIError: Error, Sendable, Equatable {
    /// The engine answered, but not with 2xx.
    case badStatus(engine: LocalAIEngineKind, status: Int)
    /// The engine answered 2xx, but the payload was not the shape we parse.
    case malformedResponse(engine: LocalAIEngineKind)
}

/// llama.cpp `/metrics` (Prometheus exposition gauges).
public struct LlamaCppMetrics: Sendable, Equatable {
    /// `llamacpp:predicted_tokens_seconds` — generated tokens per second.
    public let decodeTokPerSec: Double?
    /// `llamacpp:prompt_tokens_seconds` — prompt tokens per second.
    public let prefillTokPerSec: Double?
    /// `llamacpp:kv_cache_usage_ratio` — KV cache fill, 0...1.
    public let kvCacheUsageRatio: Double?
}

/// vLLM `/metrics` (Prometheus exposition gauges).
public struct VLLMMetrics: Sendable, Equatable {
    /// `vllm:avg_generation_throughput_toks_per_s`.
    public let decodeTokPerSec: Double?
    /// `vllm:avg_prompt_throughput_toks_per_s`.
    public let prefillTokPerSec: Double?
    /// `vllm:gpu_prefix_cache_hit_rate`, 0...1.
    public let gpuPrefixCacheHitRate: Double?
}

/// The `localai` workstation module. An actor because it owns one piece of
/// mutable state — the most recent speed test per engine — which backfills
/// decode/prefill/TTFT for engines that expose no live rates (Ollama, LM
/// Studio, MLX). TTFT is a point-in-time measurement by definition, so the
/// last test is the honest number the UI shows.
public actor LocalAIModule: WorkstationModule {
    public nonisolated var id: String { "localai" }
    public nonisolated var displayName: String { "Local AI" }
    public nonisolated var sampleInterval: Duration { .seconds(2) }
    public nonisolated var actions: [ModuleActionDescriptor] { Self.moduleActions }

    private static let moduleActions: [ModuleActionDescriptor] = [
        ModuleActionDescriptor(id: "run-speed-test", title: "Run Speed Test", risk: .read, targetRequired: true),
        ModuleActionDescriptor(id: "load-model", title: "Load Model", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "unload-model", title: "Unload Model", risk: .localWrite, targetRequired: true),
        ModuleActionDescriptor(id: "restart-engine", title: "Restart Engine", risk: .localWrite, targetRequired: true),
    ]

    /// Fixed benchmark prompt for `Run Speed Test`; `num_predict` is capped
    /// at 64 so a test never runs away on a slow engine.
    public static let speedTestPrompt = "Say hello."

    /// Config-store key the app persists the speed-test history under.
    public static let speedTestConfigKey = "localai_speed_tests_v1"

    private let endpoints: LocalAIEndpoints
    private let client: any LocalAIHTTPClient
    private var lastSpeedTests: [LocalAIEngineKind: LocalAISpeedTestResult] = [:]

    public init(
        endpoints: LocalAIEndpoints = LocalAIEndpoints(),
        client: any LocalAIHTTPClient = URLSessionLocalAIHTTPClient()
    ) {
        self.endpoints = endpoints
        self.client = client
    }

    // MARK: - WorkstationModule contract

    /// `.available` when any configured engine root answers 2xx, else
    /// `.notInstalled` (no engine installed or running).
    public func availability() async -> ModuleAvailability {
        var anyReachable = false
        await withTaskGroup(of: Bool.self) { group in
            for engine in LocalAIEngineKind.allCases {
                group.addTask {
                    guard let (_, status) = try? await self.client.get(url: self.endpoints.url(for: engine)) else {
                        return false
                    }
                    return (200...299).contains(status)
                }
            }
            for await reachable in group where reachable {
                anyReachable = true
            }
        }
        return anyReachable ? .available : .notInstalled
    }

    /// One `ModuleSnapshot` for the collector bus / sync frames:
    /// `decodeTokPerSec`, `prefillTokPerSec`, `ttftMs`, `activeModels`,
    /// `vramBytes`, `bottleneck` — each present when a value exists.
    public func sample() async throws -> ModuleSnapshot {
        let detailed = await sampleDetailed()
        var metrics: [String: ModuleMetricValue] = [
            "activeModels": .number(Double(detailed.activeModelCount)),
            "vramBytes": .number(Double(detailed.totalVramBytes)),
        ]
        if let primary = detailed.engines.first(where: { $0.decodeTokPerSec != nil }) {
            if let decode = primary.decodeTokPerSec { metrics["decodeTokPerSec"] = .number(decode) }
            if let prefill = primary.prefillTokPerSec { metrics["prefillTokPerSec"] = .number(prefill) }
            if let ttft = primary.ttftMs { metrics["ttftMs"] = .number(ttft) }
        }

        let reachableEngines = detailed.engines.filter(\.isReachable)
        let status: String
        let summary: String
        if reachableEngines.isEmpty {
            status = "down"
            summary = "No local engines reachable"
            metrics["bottleneck"] = .text("No engines running")
        } else {
            let primary = detailed.engines.first(where: { $0.decodeTokPerSec != nil }) ?? reachableEngines[0]
            var parts = [primary.engine.rawValue]
            if let model = primary.models.first?.name { parts.append(model) }
            if let decode = primary.decodeTokPerSec { parts.append(String(format: "%.1f tok/s", decode)) }
            summary = parts.joined(separator: " · ")
            status = detailed.bottleneckSummary == nil ? "ok" : "warn"
            metrics["bottleneck"] = .text(detailed.bottleneckSummary ?? LocalAIBottleneck.none.description)
        }
        return ModuleSnapshot(
            moduleID: id,
            timestamp: detailed.timestamp,
            status: status,
            summary: summary,
            metrics: metrics
        )
    }

    // MARK: - Sampling

    /// Probes every engine concurrently (a hanging endpoint must never stall
    /// the 2 s cadence) and folds resident models, live rates and the
    /// bottleneck classification into one snapshot.
    public func sampleDetailed(
        thermalCelsius: Double? = nil,
        memoryPressure: MemoryMetrics.Pressure? = nil
    ) async -> LocalAISnapshot {
        let order = LocalAIEngineKind.allCases
        let probed = await withTaskGroup(of: LocalAIEngineStatus.self) { group in
            for engine in order {
                group.addTask {
                    await Self.probeEngine(
                        engine,
                        endpoints: self.endpoints,
                        client: self.client,
                        thermalCelsius: thermalCelsius,
                        memoryPressure: memoryPressure
                    )
                }
            }
            var byEngine: [LocalAIEngineKind: LocalAIEngineStatus] = [:]
            for await status in group {
                byEngine[status.engine] = status
            }
            return byEngine
        }

        // Task-group completion order is nondeterministic — restore the
        // stable allCases order, then backfill from speed tests.
        let engines = order.compactMap { probed[$0] }.map { applySpeedTestFallback(to: $0) }
        let allModels = engines.flatMap(\.models)
        let bottleneck = Self.classifyBottleneck(
            models: allModels,
            thermalCelsius: thermalCelsius,
            memoryPressure: memoryPressure
        )
        let anyReachable = engines.contains { $0.isReachable }
        return LocalAISnapshot(
            timestamp: .now,
            engines: engines,
            primaryDecodeTokPerSec: engines.first(where: { $0.decodeTokPerSec != nil })?.decodeTokPerSec,
            totalVramBytes: allModels.compactMap(\.vramBytes).reduce(0, +),
            activeModelCount: allModels.count,
            bottleneckSummary: anyReachable && bottleneck != .none ? bottleneck.description : nil
        )
    }

    /// Fills decode/prefill/TTFT from the engine's most recent speed test
    /// when the engine is reachable but exposes no live rates.
    private func applySpeedTestFallback(to status: LocalAIEngineStatus) -> LocalAIEngineStatus {
        guard status.isReachable,
              status.decodeTokPerSec == nil,
              let test = lastSpeedTests[status.engine]
        else { return status }
        return LocalAIEngineStatus(
            id: status.id,
            engine: status.engine,
            endpoint: status.endpoint,
            isReachable: status.isReachable,
            models: status.models,
            decodeTokPerSec: test.decodeTokPerSec,
            prefillTokPerSec: test.prefillTokPerSec,
            ttftMs: test.ttftMs,
            promptCacheHitRatio: status.promptCacheHitRatio,
            tokensPerJoule: status.tokensPerJoule,
            bottleneck: status.bottleneck
        )
    }

    /// Probes one engine root for reachability, then pulls that engine's
    /// own data endpoints. Static (nonisolated) so task-group children never
    /// hop back to the actor mid-sample.
    private static func probeEngine(
        _ engine: LocalAIEngineKind,
        endpoints: LocalAIEndpoints,
        client: any LocalAIHTTPClient,
        thermalCelsius: Double?,
        memoryPressure: MemoryMetrics.Pressure?
    ) async -> LocalAIEngineStatus {
        let base = endpoints.url(for: engine)
        var reachable = false
        if let (_, status) = try? await client.get(url: base), (200...299).contains(status) {
            reachable = true
        }

        var models: [LocalAIResidentModel] = []
        var decode: Double?
        var prefill: Double?
        var cacheHit: Double?

        if reachable {
            let baseString = base.absoluteString
            switch engine {
            case .ollama:
                if let (data, status) = try? await client.get(url: base.appending(path: "api/ps")),
                   (200...299).contains(status) {
                    models = parseOllamaPS(data, endpoint: baseString)
                }
            case .llamaCpp:
                if let (text, status) = try? await client.get(url: base.appending(path: "metrics")),
                   (200...299).contains(status) {
                    let metrics = parseLlamaCppMetrics(String(decoding: text, as: UTF8.self))
                    decode = metrics.decodeTokPerSec
                    prefill = metrics.prefillTokPerSec
                    // KV cache fill is not a prefix-cache hit rate — parsed
                    // for completeness, not mapped onto promptCacheHitRatio.
                }
                if let (data, status) = try? await client.get(url: base.appending(path: "slots")),
                   (200...299).contains(status) {
                    models = parseLlamaCppSlots(data, endpoint: baseString)
                }
            case .lmStudio, .mlx:
                if let (data, status) = try? await client.get(url: base.appending(path: "v1/models")),
                   (200...299).contains(status) {
                    models = parseOpenAIModels(data, engine: engine, endpoint: baseString)
                }
            case .vllm:
                if let (text, status) = try? await client.get(url: base.appending(path: "metrics")),
                   (200...299).contains(status) {
                    let metrics = parseVLLMMetrics(String(decoding: text, as: UTF8.self))
                    decode = metrics.decodeTokPerSec
                    prefill = metrics.prefillTokPerSec
                    cacheHit = metrics.gpuPrefixCacheHitRate
                }
                if let (data, status) = try? await client.get(url: base.appending(path: "v1/models")),
                   (200...299).contains(status) {
                    models = parseOpenAIModels(data, engine: engine, endpoint: baseString)
                }
            }
        }

        return LocalAIEngineStatus(
            id: engine.rawValue,
            engine: engine,
            endpoint: base.absoluteString,
            isReachable: reachable,
            models: models,
            decodeTokPerSec: decode,
            prefillTokPerSec: prefill,
            ttftMs: nil, // filled from the last speed test by the actor
            promptCacheHitRatio: cacheHit,
            tokensPerJoule: nil,
            bottleneck: classifyBottleneck(
                models: models,
                thermalCelsius: thermalCelsius,
                memoryPressure: memoryPressure
            )
        )
    }

    // MARK: - Static parsers (zero SDKs, zero web UI scraping)

    /// Ollama `/api/ps` — resident models with size, VRAM, quantization and
    /// context length. Malformed payloads yield an empty list, never a crash.
    public static func parseOllamaPS(_ data: Data, endpoint: String) -> [LocalAIResidentModel] {
        guard let response = try? JSONDecoder().decode(OllamaModelsResponse.self, from: data) else {
            return []
        }
        return (response.models ?? []).map { model in
            LocalAIResidentModel(
                id: "\(endpoint)/\(model.name)",
                name: model.name,
                quant: model.details?.quantizationLevel,
                sizeBytes: model.size ?? 0,
                vramBytes: model.sizeVram,
                contextLength: model.contextLength ?? model.contextWindowLength,
                contextUsed: nil,
                engine: .ollama
            )
        }
    }

    /// Ollama `/api/tags` — the on-disk store listing: sizes and quants, but
    /// no VRAM or context (those only exist for resident models).
    public static func parseOllamaTags(_ data: Data, endpoint: String) -> [LocalAIResidentModel] {
        guard let response = try? JSONDecoder().decode(OllamaModelsResponse.self, from: data) else {
            return []
        }
        return (response.models ?? []).map { model in
            LocalAIResidentModel(
                id: "\(endpoint)/\(model.name)",
                name: model.name,
                quant: model.details?.quantizationLevel,
                sizeBytes: model.size ?? 0,
                vramBytes: nil,
                contextLength: nil,
                contextUsed: nil,
                engine: .ollama
            )
        }
    }

    /// Ollama `/api/generate` (non-streaming) speed-test math:
    /// decode = `eval_count / (eval_duration / 1e9)`,
    /// prefill = `prompt_eval_count / (prompt_eval_duration / 1e9)`,
    /// TTFT = `(load_duration + prompt_eval_duration) / 1e6` — all durations
    /// are nanoseconds. A fully cached prompt (0 tokens in 0 ns) reads as
    /// 0 tok/s; tokens with zero duration is impossible and throws.
    public static func parseOllamaGenerateSpeedTest(
        _ data: Data,
        model: String,
        machineName: String,
        timestamp: Date = .now
    ) throws -> LocalAISpeedTestResult {
        let response: OllamaGenerateResponse
        do {
            response = try JSONDecoder().decode(OllamaGenerateResponse.self, from: data)
        } catch {
            throw LocalAIError.malformedResponse(engine: .ollama)
        }
        return LocalAISpeedTestResult(
            id: UUID(),
            timestamp: timestamp,
            engine: .ollama,
            model: model,
            machineName: machineName,
            decodeTokPerSec: try tokensPerSecond(tokens: response.evalCount, durationNanos: response.evalDuration),
            prefillTokPerSec: try tokensPerSecond(tokens: response.promptEvalCount, durationNanos: response.promptEvalDuration),
            ttftMs: (response.loadDuration + response.promptEvalDuration) / 1e6,
            promptTokens: response.promptEvalCount,
            outputTokens: response.evalCount
        )
    }

    /// llama.cpp `/metrics` — Prometheus exposition.
    public static func parseLlamaCppMetrics(_ text: String) -> LlamaCppMetrics {
        LlamaCppMetrics(
            decodeTokPerSec: prometheusValue(text, metric: "llamacpp:predicted_tokens_seconds"),
            prefillTokPerSec: prometheusValue(text, metric: "llamacpp:prompt_tokens_seconds"),
            kvCacheUsageRatio: prometheusValue(text, metric: "llamacpp:kv_cache_usage_ratio")
        )
    }

    /// llama.cpp `/slots` — one resident model per slot.
    public static func parseLlamaCppSlots(_ data: Data, endpoint: String) -> [LocalAIResidentModel] {
        guard let response = try? JSONDecoder().decode(LlamaCppSlotsResponse.self, from: data) else {
            return []
        }
        return (response.slots ?? []).map { slot in
            LocalAIResidentModel(
                id: "\(endpoint)/\(slot.id)",
                name: slot.modelPath ?? slot.model ?? "slot \(slot.id)",
                quant: nil,
                sizeBytes: 0,
                vramBytes: nil,
                contextLength: slot.nCtx,
                contextUsed: slot.nPast,
                engine: .llamaCpp
            )
        }
    }

    /// `/v1/models` for the OpenAI-compatible engines (LM Studio, MLX, vLLM).
    public static func parseOpenAIModels(
        _ data: Data,
        engine: LocalAIEngineKind,
        endpoint: String
    ) -> [LocalAIResidentModel] {
        guard let response = try? JSONDecoder().decode(OpenAIModelsResponse.self, from: data) else {
            return []
        }
        return (response.data ?? []).map { entry in
            LocalAIResidentModel(
                id: "\(endpoint)/\(entry.id)",
                name: entry.id,
                quant: nil,
                sizeBytes: 0, // /v1/models carries no sizes
                vramBytes: nil,
                contextLength: nil,
                contextUsed: nil,
                engine: engine
            )
        }
    }

    /// vLLM `/metrics` — Prometheus exposition.
    public static func parseVLLMMetrics(_ text: String) -> VLLMMetrics {
        VLLMMetrics(
            decodeTokPerSec: prometheusValue(text, metric: "vllm:avg_generation_throughput_toks_per_s"),
            prefillTokPerSec: prometheusValue(text, metric: "vllm:avg_prompt_throughput_toks_per_s"),
            gpuPrefixCacheHitRate: prometheusValue(text, metric: "vllm:gpu_prefix_cache_hit_rate")
        )
    }

    /// Bottleneck classification, most actionable first: thermal throttling
    /// (≥ 90 °C — the repo's critical threshold), then critical memory
    /// pressure paging, then a fully CPU-offloaded model (VRAM 0), then a
    /// partial VRAM spill (VRAM < size). Models whose VRAM is unknown are
    /// skipped. Quiet and compute-bound otherwise.
    public static func classifyBottleneck(
        models: [LocalAIResidentModel],
        thermalCelsius: Double? = nil,
        memoryPressure: MemoryMetrics.Pressure? = nil
    ) -> LocalAIBottleneck {
        if let thermalCelsius, thermalCelsius >= 90 {
            return .thermal
        }
        if memoryPressure == .critical {
            return .paging
        }
        if models.contains(where: { $0.vramBytes == 0 }) {
            return .cpuOffload
        }
        if models.contains(where: { model in
            guard let vram = model.vramBytes else { return false }
            return vram < model.sizeBytes
        }) {
            return .vramSpill
        }
        return .none
    }

    // MARK: - Operations

    /// `Run Speed Test`: POSTs a fixed prompt with `num_predict: 64`,
    /// `stream: false`, and records the result for this engine.
    public func runOllamaSpeedTest(model: String, machineName: String) async throws -> LocalAISpeedTestResult {
        let body = try Self.ollamaGenerateBody(OllamaGenerateRequest(
            model: model,
            prompt: Self.speedTestPrompt,
            numPredict: 64
        ))
        let (data, status) = try await client.post(url: endpoints.ollama.appending(path: "api/generate"), body: body)
        guard (200...299).contains(status) else {
            throw LocalAIError.badStatus(engine: .ollama, status: status)
        }
        let result = try Self.parseOllamaGenerateSpeedTest(data, model: model, machineName: machineName)
        lastSpeedTests[.ollama] = result
        return result
    }

    /// `Unload Model`: keeps the model out of memory (`keep_alive: 0`).
    public func unloadOllamaModel(model: String) async throws {
        try await keepOllamaModelLoaded(model: model, keepAlive: .unloadImmediately)
    }

    /// `Load Model`: pulls the model into memory and keeps it warm for 5 m.
    public func loadOllamaModel(model: String) async throws {
        try await keepOllamaModelLoaded(model: model, keepAlive: .loadDuration("5m"))
    }

    private func keepOllamaModelLoaded(
        model: String,
        keepAlive: OllamaGenerateRequest.KeepAlive
    ) async throws {
        let body = try Self.ollamaGenerateBody(OllamaGenerateRequest(model: model, keepAlive: keepAlive))
        let (_, status) = try await client.post(url: endpoints.ollama.appending(path: "api/generate"), body: body)
        guard (200...299).contains(status) else {
            throw LocalAIError.badStatus(engine: .ollama, status: status)
        }
    }

    // MARK: - Speed-test history codec

    /// Encodes the history as a JSON string for the config store. Keys are
    /// sorted and timestamps ISO 8601 (ms precision) so the blob is stable
    /// across platforms and diffable in place.
    public static func encodeSpeedTests(_ tests: [LocalAISpeedTestResult]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            // Constructed here (not captured): the strategy closure is
            // @Sendable and ISO8601DateFormatter is not.
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return String(decoding: try encoder.encode(tests), as: UTF8.self)
    }

    /// Decodes a history written by `encodeSpeedTests(_:)`.
    public static func decodeSpeedTests(_ json: String) throws -> [LocalAISpeedTestResult] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            guard let date = formatter.date(from: text) else {
                throw DecodingError.dataCorrupted(DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Speed test timestamps must be ISO 8601 with fractional seconds."
                ))
            }
            return date
        }
        return try decoder.decode([LocalAISpeedTestResult].self, from: Data(json.utf8))
    }

    // MARK: - Parser helpers

    /// Tokens per second from an Ollama ns duration; 0 tokens in 0 ns is a
    /// fully cached prompt (rate 0), tokens with no duration is impossible.
    private static func tokensPerSecond(tokens: Int, durationNanos: Double) throws -> Double {
        if tokens == 0 {
            return 0
        }
        guard durationNanos > 0 else {
            throw LocalAIError.malformedResponse(engine: .ollama)
        }
        return Double(tokens) / (durationNanos / 1e9)
    }

    /// Last value of `metric` in a Prometheus exposition body, e.g.
    /// `llamacpp:predicted_tokens_seconds 42.25`. Comment lines are skipped;
    /// labelled series (`name{...} value`) are matched by name prefix.
    static func prometheusValue(_ text: String, metric: String) -> Double? {
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let name = parts[0].prefix(while: { $0 != "{" })
            guard name == metric, let value = Double(parts[1]) else { continue }
            return value
        }
        return nil
    }

    private static func ollamaGenerateBody(_ request: OllamaGenerateRequest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(request)
    }

    // MARK: - Engine payload shapes

    private struct OllamaModelsResponse: Decodable {
        let models: [Model]?

        struct Model: Decodable {
            let name: String
            let size: UInt64?
            let sizeVram: UInt64?
            let contextLength: Int?
            let contextWindowLength: Int?
            let details: Details?

            struct Details: Decodable {
                let quantizationLevel: String?

                enum CodingKeys: String, CodingKey {
                    case quantizationLevel = "quantization_level"
                }
            }

            enum CodingKeys: String, CodingKey {
                case name, size, details
                case sizeVram = "size_vram"
                case contextLength = "context_length"
                case contextWindowLength = "context_window_length"
            }
        }
    }

    private struct OllamaGenerateResponse: Decodable {
        let loadDuration: Double
        let promptEvalCount: Int
        let promptEvalDuration: Double
        let evalCount: Int
        let evalDuration: Double

        enum CodingKeys: String, CodingKey {
            case loadDuration = "load_duration"
            case promptEvalCount = "prompt_eval_count"
            case promptEvalDuration = "prompt_eval_duration"
            case evalCount = "eval_count"
            case evalDuration = "eval_duration"
        }
    }

    private struct LlamaCppSlotsResponse: Decodable {
        let slots: [Slot]?

        struct Slot: Decodable {
            let id: Int
            let nCtx: Int?
            let nPast: Int?
            let modelPath: String?
            let model: String?

            enum CodingKeys: String, CodingKey {
                case id, model
                case nCtx = "n_ctx"
                case nPast = "n_past"
                case modelPath = "model_path"
            }
        }
    }

    private struct OpenAIModelsResponse: Decodable {
        let data: [Entry]?

        struct Entry: Decodable {
            let id: String
        }
    }

    /// `/api/generate` request. `keep_alive` is polymorphic on the wire —
    /// `0` unloads immediately, `"5m"` keeps the model warm — so it gets a
    /// single-value enum instead of two request types.
    private struct OllamaGenerateRequest: Encodable {
        let model: String
        var prompt: String?
        var numPredict: Int?
        var keepAlive: KeepAlive?
        let stream: Bool

        init(model: String, prompt: String? = nil, numPredict: Int? = nil, keepAlive: KeepAlive? = nil) {
            self.model = model
            self.prompt = prompt
            self.numPredict = numPredict
            self.keepAlive = keepAlive
            self.stream = false
        }

        enum CodingKeys: String, CodingKey {
            case model, prompt, stream
            case numPredict = "num_predict"
            case keepAlive = "keep_alive"
        }

        enum KeepAlive: Encodable, Sendable {
            case unloadImmediately
            case loadDuration(String)

            func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .unloadImmediately: try container.encode(0)
                case .loadDuration(let duration): try container.encode(duration)
                }
            }
        }
    }
}
