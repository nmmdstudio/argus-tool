import ArgusCore
import ArgusShared
import Foundation
import Testing

// Milestone 9 Track 1 — `localai` module. Parser math against pinned engine
// fixtures, the bottleneck classifier, the WorkstationModule contract through
// a stubbed HTTP client (no network), and the speed-test history codec.

@Suite
struct LocalAIModuleTests {

    // -- helpers ------------------------------------------------------------

    /// Routes by URL path; every POST body is recorded so payload assertions
    /// are exact. Unknown paths behave like a closed port.
    private actor StubLocalAIClient: LocalAIHTTPClient {
        private var getResponses: [String: (Data, Int)]
        private var postResponses: [String: (Data, Int)]
        private(set) var posts: [(path: String, body: Data)] = []

        init(
            get: [String: (Data, Int)] = [:],
            post: [String: (Data, Int)] = [:]
        ) {
            getResponses = get
            postResponses = post
        }

        func get(url: URL) async throws -> (Data, Int) {
            guard let response = getResponses[Self.key(url)] else {
                throw URLError(.cannotConnectToHost)
            }
            return response
        }

        func post(url: URL, body: Data) async throws -> (Data, Int) {
            let key = Self.key(url)
            posts.append((key, body))
            guard let response = postResponses[key] else {
                throw URLError(.cannotConnectToHost)
            }
            return response
        }

        private static func key(_ url: URL) -> String {
            url.path.isEmpty ? "/" : url.path
        }
    }

    private func json(_ string: String) -> Data {
        Data(string.utf8)
    }

    private static func resident(size: UInt64, vram: UInt64?) -> LocalAIResidentModel {
        LocalAIResidentModel(
            id: "m",
            name: "m",
            quant: nil,
            sizeBytes: size,
            vramBytes: vram,
            contextLength: nil,
            contextUsed: nil,
            engine: .ollama
        )
    }

    private static let psFixture = #"{"models":[{"name":"qwen3:14b","size":9479020544,"size_vram":7486836736,"details":{"quantization_level":"Q4_K_M"},"context_length":40960},{"name":"nomic-embed-text","size":274643546,"size_vram":274643546,"details":{"quantization_level":"Q8_0"},"context_length":2048}]}"#

    private static let generateFixture = #"{"model":"qwen3:14b","done":true,"total_duration":1000000000,"load_duration":100000000,"prompt_eval_count":50,"prompt_eval_duration":250000000,"eval_count":100,"eval_duration":500000000}"#

    // -- Ollama /api/ps -------------------------------------------------------

    @Test func ollamaPSModelsParseWithVramQuantAndContext() {
        let models = LocalAIModule.parseOllamaPS(
            json(Self.psFixture),
            endpoint: "http://127.0.0.1:11434"
        )
        #expect(models.count == 2)

        let qwen = models[0]
        #expect(qwen.id == "http://127.0.0.1:11434/qwen3:14b")
        #expect(qwen.name == "qwen3:14b")
        #expect(qwen.quant == "Q4_K_M")
        #expect(qwen.sizeBytes == 9_479_020_544)
        #expect(qwen.vramBytes == 7_486_836_736)
        #expect(qwen.contextLength == 40_960)
        #expect(qwen.contextUsed == nil)
        #expect(qwen.engine == .ollama)

        #expect(models[1].quant == "Q8_0")
    }

    @Test func malformedEnginePayloadsYieldEmptyListsNotCrashes() {
        #expect(LocalAIModule.parseOllamaPS(Data("not json".utf8), endpoint: "http://127.0.0.1:11434").isEmpty)
        #expect(LocalAIModule.parseOllamaTags(Data("not json".utf8), endpoint: "http://127.0.0.1:11434").isEmpty)
        #expect(LocalAIModule.parseLlamaCppSlots(Data("not json".utf8), endpoint: "http://127.0.0.1:8080").isEmpty)
        #expect(LocalAIModule.parseOpenAIModels(Data("not json".utf8), engine: .lmStudio, endpoint: "http://127.0.0.1:1234").isEmpty)
    }

    // -- Ollama /api/tags -----------------------------------------------------

    @Test func ollamaTagsParseWithoutVramOrContext() {
        let tags = #"{"models":[{"name":"llama3.2:3b","size":2019393189,"details":{"quantization_level":"Q4_K_M"}}]}"#
        let models = LocalAIModule.parseOllamaTags(json(tags), endpoint: "http://127.0.0.1:11434")
        #expect(models.count == 1)
        #expect(models[0].name == "llama3.2:3b")
        #expect(models[0].sizeBytes == 2_019_393_189)
        #expect(models[0].quant == "Q4_K_M")
        // The on-disk store knows nothing about residency:
        #expect(models[0].vramBytes == nil)
        #expect(models[0].contextLength == nil)
    }

    // -- Ollama /api/generate speed test -------------------------------------

    @Test func ollamaSpeedTestComputesExactRates() throws {
        let timestamp = Date(timeIntervalSince1970: 1_767_225_600)
        let result = try LocalAIModule.parseOllamaGenerateSpeedTest(
            json(Self.generateFixture),
            model: "qwen3:14b",
            machineName: "jerin-mac",
            timestamp: timestamp
        )
        #expect(result.engine == .ollama)
        #expect(result.model == "qwen3:14b")
        #expect(result.machineName == "jerin-mac")
        #expect(result.timestamp == timestamp)
        #expect(result.decodeTokPerSec == 200)   // 100 tokens / 0.5 s
        #expect(result.prefillTokPerSec == 200)  // 50 tokens / 0.25 s
        #expect(result.ttftMs == 350)            // (100 ms load + 250 ms prompt eval)
        #expect(result.promptTokens == 50)
        #expect(result.outputTokens == 100)
    }

    @Test func ollamaSpeedTestTreatsFullyCachedPromptAsZeroPrefill() throws {
        let cached = #"{"model":"m","done":true,"load_duration":0,"prompt_eval_count":0,"prompt_eval_duration":0,"eval_count":32,"eval_duration":250000000}"#
        let result = try LocalAIModule.parseOllamaGenerateSpeedTest(json(cached), model: "m", machineName: "mac")
        #expect(result.prefillTokPerSec == 0)
        #expect(result.decodeTokPerSec == 128) // 32 tokens / 0.25 s
        #expect(result.ttftMs == 0)
    }

    @Test func ollamaSpeedTestThrowsOnImpossibleDurations() {
        let impossible = #"{"model":"m","done":true,"load_duration":0,"prompt_eval_count":0,"prompt_eval_duration":0,"eval_count":10,"eval_duration":0}"#
        #expect(throws: LocalAIError.self) {
            try LocalAIModule.parseOllamaGenerateSpeedTest(json(impossible), model: "m", machineName: "mac")
        }
        #expect(throws: LocalAIError.self) {
            try LocalAIModule.parseOllamaGenerateSpeedTest(Data("not json".utf8), model: "m", machineName: "mac")
        }
    }

    // -- Ollama load / unload payloads ---------------------------------------

    @Test func unloadSendsKeepAliveZeroAndLoadKeepsModelWarm() async throws {
        let stub = StubLocalAIClient(post: ["/api/generate": (json(#"{"done":true}"#), 200)])
        let module = LocalAIModule(client: stub)

        try await module.unloadOllamaModel(model: "qwen3:14b")
        try await module.loadOllamaModel(model: "qwen3:14b")

        let posts = await stub.posts
        #expect(posts.count == 2)
        #expect(posts.map { $0.path } == ["/api/generate", "/api/generate"])
        #expect(String(decoding: posts[0].body, as: UTF8.self) == #"{"keep_alive":0,"model":"qwen3:14b","stream":false}"#)
        #expect(String(decoding: posts[1].body, as: UTF8.self) == #"{"keep_alive":"5m","model":"qwen3:14b","stream":false}"#)
    }

    // -- llama.cpp -----------------------------------------------------------

    @Test func llamaCppMetricsParseFromPrometheusExposition() {
        let exposition = """
        # HELP llamacpp:prompt_tokens_seconds Prompt tokens per second
        # TYPE llamacpp:prompt_tokens_seconds gauge
        llamacpp:prompt_tokens_seconds 145.5
        # HELP llamacpp:predicted_tokens_seconds Predicted tokens per second
        # TYPE llamacpp:predicted_tokens_seconds gauge
        llamacpp:predicted_tokens_seconds 42.25
        # HELP llamacpp:kv_cache_usage_ratio KV cache usage
        # TYPE llamacpp:kv_cache_usage_ratio gauge
        llamacpp:kv_cache_usage_ratio 0.37
        """
        let metrics = LocalAIModule.parseLlamaCppMetrics(exposition)
        #expect(metrics.decodeTokPerSec == 42.25)
        #expect(metrics.prefillTokPerSec == 145.5)
        #expect(metrics.kvCacheUsageRatio == 0.37)
    }

    @Test func missingPrometheusMetricsStayNil() {
        let metrics = LocalAIModule.parseLlamaCppMetrics("# nothing here\nunrelated_metric{env=\"x\"} 1.0\n")
        #expect(metrics.decodeTokPerSec == nil)
        #expect(metrics.prefillTokPerSec == nil)
        #expect(metrics.kvCacheUsageRatio == nil)
    }

    @Test func llamaCppSlotsParseResidentContext() {
        let slots = #"{"slots":[{"id":0,"n_ctx":8192,"n_past":512,"model_path":"/models/qwen3-14b-q4.gguf"},{"id":1,"n_ctx":4096,"n_past":0,"model":"m.gguf"}]}"#
        let models = LocalAIModule.parseLlamaCppSlots(json(slots), endpoint: "http://127.0.0.1:8080")
        #expect(models.count == 2)
        #expect(models[0].id == "http://127.0.0.1:8080/0")
        #expect(models[0].name == "/models/qwen3-14b-q4.gguf")
        #expect(models[0].contextLength == 8192)
        #expect(models[0].contextUsed == 512)
        #expect(models[0].engine == .llamaCpp)
        #expect(models[1].name == "m.gguf")
        #expect(models[1].contextUsed == 0)
    }

    // -- OpenAI-compatible /v1/models ----------------------------------------

    @Test(arguments: [LocalAIEngineKind.lmStudio, .mlx, .vllm])
    func openAIModelsParseForEveryCompatibleEngine(_ engine: LocalAIEngineKind) {
        let payload = #"{"object":"list","data":[{"id":"qwen/qwen3-14b","object":"model","created":1719999999,"owned_by":"lmstudio"}]}"#
        let models = LocalAIModule.parseOpenAIModels(
            json(payload),
            engine: engine,
            endpoint: "http://127.0.0.1:1234"
        )
        #expect(models.count == 1)
        #expect(models[0].name == "qwen/qwen3-14b")
        #expect(models[0].id == "http://127.0.0.1:1234/qwen/qwen3-14b")
        #expect(models[0].engine == engine)
        // /v1/models carries no sizes:
        #expect(models[0].sizeBytes == 0)
        #expect(models[0].vramBytes == nil)
    }

    // -- vLLM ----------------------------------------------------------------

    @Test func vllmMetricsParseFromPrometheusExposition() {
        let exposition = """
        # TYPE vllm:avg_generation_throughput_toks_per_s gauge
        vllm:avg_generation_throughput_toks_per_s 12.5
        # TYPE vllm:avg_prompt_throughput_toks_per_s gauge
        vllm:avg_prompt_throughput_toks_per_s 240.0
        # TYPE vllm:gpu_prefix_cache_hit_rate gauge
        vllm:gpu_prefix_cache_hit_rate 0.42
        """
        let metrics = LocalAIModule.parseVLLMMetrics(exposition)
        #expect(metrics.decodeTokPerSec == 12.5)
        #expect(metrics.prefillTokPerSec == 240)
        #expect(metrics.gpuPrefixCacheHitRate == 0.42)
    }

    // -- Bottleneck classification -------------------------------------------

    @Test func vramBelowSizeClassifiesAsVRAMSpill() {
        #expect(LocalAIModule.classifyBottleneck(models: [Self.resident(size: 10, vram: 6)]) == .vramSpill)
    }

    @Test func zeroVramClassifiesAsCPUOffload() {
        #expect(LocalAIModule.classifyBottleneck(models: [Self.resident(size: 10, vram: 0)]) == .cpuOffload)
    }

    @Test func criticalMemoryPressureClassifiesAsPaging() {
        #expect(
            LocalAIModule.classifyBottleneck(
                models: [Self.resident(size: 10, vram: 6)],
                memoryPressure: .critical
            ) == .paging
        )
    }

    @Test func hotThermalOutranksVRAMSpill() {
        #expect(
            LocalAIModule.classifyBottleneck(
                models: [Self.resident(size: 10, vram: 6)],
                thermalCelsius: 91
            ) == .thermal
        )
    }

    @Test func healthyModelsClassifyAsNone() {
        #expect(LocalAIModule.classifyBottleneck(models: [Self.resident(size: 10, vram: 10)]) == .none)
        // Unknown VRAM (OpenAI-compatible engines) never invents a bottleneck.
        #expect(LocalAIModule.classifyBottleneck(models: [Self.resident(size: 10, vram: nil)]) == .none)
        #expect(
            LocalAIModule.classifyBottleneck(
                models: [],
                thermalCelsius: 45,
                memoryPressure: .nominal
            ) == .none
        )
        #expect(LocalAIBottleneck.none.description == "Compute bound")
        #expect(LocalAIBottleneck.vramSpill.description == "VRAM spill to system memory")
    }

    // -- WorkstationModule contract ------------------------------------------

    @Test func moduleContractMetadata() {
        // Hoist the actor's immutable properties into locals: the #expect
        // macro rewrites call chains into nonisolated closures, which must
        // not touch actor state directly.
        let module = LocalAIModule()
        let id = module.id
        let displayName = module.displayName
        let sampleInterval = module.sampleInterval
        let actions = module.actions
        let allActionsTargetAModel = actions.allSatisfy(\.targetRequired)

        #expect(id == "localai")
        #expect(displayName == "Local AI")
        #expect(sampleInterval == .seconds(2))
        #expect(actions.map(\.id) == ["run-speed-test", "load-model", "unload-model", "restart-engine"])
        #expect(actions.map(\.risk) == [.read, .localWrite, .localWrite, .localWrite])
        #expect(allActionsTargetAModel)
    }

    @Test func availabilityRequiresA2xxEngineRoot() async {
        let up = LocalAIModule(client: StubLocalAIClient(get: ["/": (Data(), 200)]))
        #expect(await up.availability() == .available)

        let erroring = LocalAIModule(client: StubLocalAIClient(get: ["/": (Data(), 500)]))
        #expect(await erroring.availability() == .notInstalled)

        let dark = LocalAIModule(client: StubLocalAIClient())
        #expect(await dark.availability() == .notInstalled)
    }

    @Test func sampleProducesExpectedKeysThroughTheStubbedClient() async throws {
        // Healthy resident set: model fully in VRAM, so no bottleneck.
        let ps = #"{"models":[{"name":"qwen3:14b","size":9479020544,"size_vram":9479020544,"details":{"quantization_level":"Q4_K_M"},"context_length":40960}]}"#
        let stub = StubLocalAIClient(
            get: [
                "/": (Data(), 200),
                "/api/ps": (json(ps), 200),
            ],
            post: ["/api/generate": (json(Self.generateFixture), 200)]
        )
        let module = LocalAIModule(client: stub)

        // Before any speed test: counts are live; rates have no source yet.
        let cold = try await module.sample()
        #expect(cold.moduleID == "localai")
        #expect(cold.status == "ok")
        #expect(cold.summary == "Ollama · qwen3:14b")
        #expect(cold.metrics["activeModels"] == .number(1))
        #expect(cold.metrics["vramBytes"] == .number(9_479_020_544))
        #expect(cold.metrics["bottleneck"] == .text("Compute bound"))
        #expect(cold.metrics["decodeTokPerSec"] == nil)

        let detailed = await module.sampleDetailed()
        let engines = detailed.engines
        let engineOrder = engines.map(\.engine)
        let everyRootReachable = engines.allSatisfy(\.isReachable) // stub answers every root
        #expect(engineOrder == LocalAIEngineKind.allCases)
        #expect(everyRootReachable)
        #expect(detailed.activeModelCount == 1)
        #expect(detailed.bottleneckSummary == nil)

        // Speed test: fixed prompt, 64-token cap, non-streaming.
        let result = try await module.runOllamaSpeedTest(model: "qwen3:14b", machineName: "jerin-mac")
        #expect(result.decodeTokPerSec == 200)
        let posts = await stub.posts
        #expect(posts.count == 1)
        #expect(String(decoding: posts[0].body, as: UTF8.self) == #"{"model":"qwen3:14b","num_predict":64,"prompt":"Say hello.","stream":false}"#)

        // After the test, its rates backfill the snapshot.
        let warm = try await module.sample()
        #expect(warm.status == "ok")
        #expect(warm.summary == "Ollama · qwen3:14b · 200.0 tok/s")
        #expect(warm.metrics["decodeTokPerSec"] == .number(200))
        #expect(warm.metrics["prefillTokPerSec"] == .number(200))
        #expect(warm.metrics["ttftMs"] == .number(350))
        #expect(warm.metrics["activeModels"] == .number(1))
    }

    @Test func sampleReportsDownWhenNoEngineAnswers() async throws {
        let module = LocalAIModule(client: StubLocalAIClient())
        let snapshot = try await module.sample()
        #expect(snapshot.status == "down")
        #expect(snapshot.summary == "No local engines reachable")
        #expect(snapshot.metrics["bottleneck"] == .text("No engines running"))
        #expect(snapshot.metrics["activeModels"] == .number(0))
    }

    // -- Speed-test history codec ---------------------------------------------

    @Test func speedTestHistoryRoundTrips() throws {
        let history = [
            LocalAISpeedTestResult(
                id: try #require(UUID(uuidString: "12345678-1234-5678-1234-567812345678")),
                timestamp: Date(timeIntervalSince1970: 1_767_225_600.25),
                engine: .ollama,
                model: "qwen3:14b",
                machineName: "jerin-mac",
                decodeTokPerSec: 81.4,
                prefillTokPerSec: 260.5,
                ttftMs: 213.75,
                promptTokens: 26,
                outputTokens: 61
            ),
            LocalAISpeedTestResult(
                id: try #require(UUID(uuidString: "87654321-4321-8765-4321-876543218765")),
                timestamp: Date(timeIntervalSince1970: 1_767_225_700),
                engine: .llamaCpp,
                model: "qwen3-14b-q4.gguf",
                machineName: "jerin-mac",
                decodeTokPerSec: 42.25,
                prefillTokPerSec: 145.5,
                ttftMs: 305.5,
                promptTokens: 50,
                outputTokens: 32
            ),
        ]

        #expect(LocalAIModule.speedTestConfigKey == "localai_speed_tests_v1")
        let encoded = try LocalAIModule.encodeSpeedTests(history)
        #expect(encoded.contains("\"Ollama\"")) // engine wire strings on the wire
        #expect(try LocalAIModule.decodeSpeedTests(encoded) == history)

        // Empty history stays an empty list, both directions.
        #expect(try LocalAIModule.decodeSpeedTests(try LocalAIModule.encodeSpeedTests([])) == [])
    }

    @Test func decodeSpeedTestsThrowsOnGarbage() {
        #expect(throws: DecodingError.self) {
            try LocalAIModule.decodeSpeedTests("not json")
        }
    }
}
