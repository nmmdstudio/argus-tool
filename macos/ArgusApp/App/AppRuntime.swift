import AppKit
import ArgusCore
import Foundation
import Observation
import ServiceManagement
import UniformTypeIdentifiers
import UserNotifications

/// Central @MainActor runtime shared by the menu-bar popover, status item,
/// dashboard window, and Settings scene (ADR-001).
@MainActor
@Observable
final class AppRuntime {
    enum RangeOption: String, CaseIterable, Identifiable {
        case live = "Live"
        case oneHour = "1h"
        case twentyFourHours = "24h"
        case sevenDays = "7d"
        case thirtyDays = "30d"

        var id: String { rawValue }

        var historyWindow: MetricsStore.HistoryWindow? {
            switch self {
            case .live: nil
            case .oneHour: .oneHour
            case .twentyFourHours: .twentyFourHours
            case .sevenDays: .sevenDays
            case .thirtyDays: .thirtyDays
            }
        }
    }

    enum ExportFormat: String, CaseIterable, Identifiable {
        case csv = "CSV"
        case json = "JSON"
        var id: String { rawValue }
    }

    // Live telemetry & ports
    var latestSnapshot: SystemSnapshot?
    var history: [SystemSnapshot] = []
    var ports: [PortEntry] = []

    // Historical SQLite persistence
    var selectedRange: RangeOption = .live
    var historyPoints: [MetricsStore.HistoryPoint] = []
    var storeStats: MetricsStore.StoreStats?
    var storeError: String?

    // Tier 1 Host Mode
    var isHostModeEnabled: Bool = false
    var allowRemoteStop: Bool = false
    var pairingPayload: PairingPayload?
    var connectedViewers: Int = 0
    var hostError: String?

    // Homebrew updates
    var outdatedPackages: [OutdatedPackage] = []
    var isCheckingUpdates: Bool = false
    var lastUpdatesCheck: Date?
    var updatesError: String?

    // Settings
    var launchAtLoginEnabled: Bool = false
    var analyticsOptOut: Bool = false
    var remoteEndpoints: RemoteEndpointConfig = RemoteEndpointConfig()
    var endpointsMessage: String?

    // UI v2 (Milestone 8)
    /// Density setting (SYSTEM.md §6), persisted under `uiDensityConfigKey`.
    var dataDensity: ArgusTheme.DataDensity = .calm
    /// `⌘K` command palette (CommandPaletteView).
    var isCommandPalettePresented: Bool = false
    /// Port PID whose row is currently showing an inline stop confirmation.
    var inlineConfirmStopPID: Int32?
    /// App launch time — drives the Overview status-line uptime.
    let startedAt: Date = .now

    // Benchmarks & Trends
    var isRecordingBenchmark: Bool = false
    var activeBenchmarkName: String = ""
    var activeBenchmarkSamples: [SystemSnapshot] = []
    var savedBenchmarks: [BenchmarkRun] = []
    var selectedBaselineID: UUID?
    var selectedCandidateID: UUID?
    var trendSummary: TrendSummary?

    // Alerts & Pro Licensing (Phase 5)
    var alertRules: [AlertRule] = AlertRule.defaults
    var recentAlerts: [AlertEvent] = []
    var licenseState: LicenseState = .free
    var isActivatingLicense: Bool = false
    var licenseMessage: String?

    // Local AI & Usage (Milestone 9)
    var localAISnapshot: LocalAISnapshot?
    var usageSummary: UsageSummary?
    var speedTestHistory: [LocalAISpeedTestResult] = []
    var isRunningSpeedTest: Bool = false
    var inlineConfirmUnloadModel: String?
    var shareUsageWithDevices: Bool = false

    // Containers, VMs & Tailnet (Milestone 10)
    var containersSnapshot: ContainersSnapshot?
    var vmsSnapshot: VMsSnapshot?
    var tailnetSnapshot: TailnetSnapshot?
    var inlineConfirmStopContainerID: String?
    var inlineConfirmStopVMID: String?
    var containerLogsTarget: ContainerSummary?
    var containerLogsText: String = ""

    // User actions & alerts
    var lastActionMessage: String?

    /// MetricsStore `app_config` key for the density setting.
    static let uiDensityConfigKey = "ui_density"

    /// Short host name for the Overview status line and popover header.
    var hostName: String {
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// How fleet viewers can reach this Mac right now (SYSTEM.md §3.1).
    var routeLabel: String {
        isHostModeEnabled ? "LAN" : "Host off"
    }

    /// Up to the three things that need the user now (popover + Overview).
    var needsAttentionItems: [String] {
        var items: [String] = recentAlerts.prefix(3).map { "\($0.title): \($0.message)" }
        if let hostError {
            items.append("Host Mode: \(hostError)")
        }
        if !outdatedPackages.isEmpty {
            items.append("\(outdatedPackages.count) outdated Homebrew packages")
        }
        return items
    }

    private let bus = CollectorBus(collectors: [
        CpuMemoryCollector(),
        GpuNpuThermalCollector(),
        NetworkBrightnessCollector(),
    ])
    private let portMonitor = PortMonitor()
    private let hostServer = HostSyncServer()
    private let homebrewChecker = HomebrewChecker()
    private let localAIModule = LocalAIModule()
    private let usageModule = UsageModule()
    private let containersModule = ContainersModule()
    private let vmsModule = VMsModule()
    private let tailnetModule = TailnetModule()
    private let tailscaleRunner = ProcessTailscaleCLIRunner()
    private let moduleRegistry = ModuleRegistry()
    private let metricsStore: MetricsStore
    private let hasPersistentStore: Bool
    private var alertEngine = AlertEngine()

    private var telemetryTask: Task<Void, Never>?
    private var portTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?
    private var localAITask: Task<Void, Never>?
    private var usageTask: Task<Void, Never>?
    private var containersTask: Task<Void, Never>?
    private var vmsTask: Task<Void, Never>?
    private var tailnetTask: Task<Void, Never>?
    private var hasStarted = false
    private let maxHistoryCount = 300 // 5 minutes at 1s cadence

    init() {
        let dbURL = MetricsStore.defaultDatabaseURL()
        do {
            self.metricsStore = try MetricsStore(databaseURL: dbURL)
            self.hasPersistentStore = true
        } catch {
            self.metricsStore = MetricsStore()
            self.hasPersistentStore = false
            self.storeError = "Using in-memory store: \(error.localizedDescription)"
        }
        self.launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    var menuBarSummary: String {
        guard let snap = latestSnapshot else {
            return "Argus"
        }
        let cpu = Int(snap.cpu.usagePercent.rounded())
        let memPct = Int(TelemetryFormat.memoryPercent(snap.memory).rounded())
        return "CPU \(cpu)% · RAM \(memPct)%"
    }

    var pairingJSON: String? {
        try? pairingPayload?.encodeCompactJSON()
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        Task {
            await moduleRegistry.register(localAIModule)
            await moduleRegistry.register(usageModule)
            await moduleRegistry.register(containersModule)
            await moduleRegistry.register(vmsModule)
            await moduleRegistry.register(tailnetModule)
            await loadInitialConfigAndPing()
            await refreshStoreStats()
        }

        localAITask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshLocalAI()
                try? await Task.sleep(for: .seconds(2))
            }
        }

        usageTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshUsage()
                try? await Task.sleep(for: .seconds(60))
            }
        }

        containersTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshContainers()
                try? await Task.sleep(for: .seconds(5))
            }
        }

        vmsTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshVMs()
                try? await Task.sleep(for: .seconds(10))
            }
        }

        tailnetTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.refreshTailnet()
                try? await Task.sleep(for: .seconds(15))
            }
        }

        telemetryTask = Task { [weak self] in
            guard let self else { return }
            let stream = await bus.stream(interval: .seconds(1))
            for await snapshot in stream {
                guard !Task.isCancelled else { break }
                self.latestSnapshot = snapshot
                self.history.append(snapshot)
                if self.history.count > self.maxHistoryCount {
                    self.history.removeFirst(self.history.count - self.maxHistoryCount)
                }
                if self.isRecordingBenchmark {
                    self.activeBenchmarkSamples.append(snapshot)
                    if self.activeBenchmarkSamples.count > 3_600 {
                        self.activeBenchmarkSamples.removeFirst(self.activeBenchmarkSamples.count - 3_600)
                    }
                }
                if self.hasPersistentStore {
                    await self.metricsStore.record(snapshot)
                }
                if self.isHostModeEnabled {
                    await self.hostServer.broadcast(snapshot: snapshot)
                    self.connectedViewers = await self.hostServer.connectedClientCount
                }
                self.evaluateAlerts(snapshot: snapshot)
            }
        }

        portTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let scanned = await Task.detached(priority: .utility) { [monitor = portMonitor] in
                    monitor.listeningPorts()
                }.value
                guard !Task.isCancelled else { break }
                self.ports = scanned
                if self.isHostModeEnabled {
                    await self.hostServer.broadcast(ports: scanned)
                    self.connectedViewers = await self.hostServer.connectedClientCount
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }

        if hasPersistentStore {
            flushTask = Task { [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled else { break }
                    do {
                        _ = try await self.metricsStore.flushSnapshots()
                        await self.refreshStoreStats()
                    } catch {
                        self.storeError = error.localizedDescription
                    }
                }
            }

            maintenanceTask = Task { [weak self] in
                guard let self else { return }
                try? await Task.sleep(for: .seconds(15))
                while !Task.isCancelled {
                    await self.runMaintenanceNow(showMessage: false)
                    try? await Task.sleep(for: .seconds(300))
                }
            }
        }
    }

    func shutdown() {
        telemetryTask?.cancel()
        portTask?.cancel()
        flushTask?.cancel()
        maintenanceTask?.cancel()
        localAITask?.cancel()
        usageTask?.cancel()
        containersTask?.cancel()
        vmsTask?.cancel()
        tailnetTask?.cancel()
        telemetryTask = nil
        portTask = nil
        flushTask = nil
        maintenanceTask = nil
        localAITask = nil
        usageTask = nil
        containersTask = nil
        vmsTask = nil
        tailnetTask = nil
        Task {
            if hasPersistentStore {
                _ = try? await metricsStore.flushSnapshots()
            }
            await hostServer.stop()
        }
    }

    // MARK: - History & Maintenance

    func selectRange(_ option: RangeOption) {
        selectedRange = option
        if let window = option.historyWindow {
            Task { await loadHistory(window: window) }
        }
    }

    func loadHistory(window: MetricsStore.HistoryWindow) async {
        guard hasPersistentStore else {
            historyPoints = []
            trendSummary = nil
            return
        }
        do {
            _ = try await metricsStore.flushSnapshots()
            let points = try await metricsStore.queryHistory(window: window)
            historyPoints = points
            trendSummary = BenchmarkAnalyzer.analyzeTrend(windowLabel: window.rawValue, points: points)
            await refreshStoreStats()
        } catch {
            storeError = error.localizedDescription
        }
    }

    func refreshStoreStats() async {
        guard hasPersistentStore else { return }
        storeStats = try? await metricsStore.stats()
    }

    func runMaintenanceNow(showMessage: Bool = true) async {
        guard hasPersistentStore else { return }
        do {
            _ = try await metricsStore.flushSnapshots()
            try await metricsStore.runRollups()
            try await metricsStore.prune()
            await refreshStoreStats()
            if let window = selectedRange.historyWindow {
                historyPoints = try await metricsStore.queryHistory(window: window)
            }
            if showMessage {
                lastActionMessage = "Rollups & retention pruning complete."
            }
        } catch {
            storeError = error.localizedDescription
        }
    }

    // MARK: - Export

    func exportMetrics(
        tier: MetricsStore.ExportTier = .raw,
        format: ExportFormat,
        window: MetricsStore.HistoryWindow = .oneHour
    ) {
        Task {
            let end = Date()
            let start: Date = switch window {
            case .oneHour: end.addingTimeInterval(-3_600)
            case .twentyFourHours: end.addingTimeInterval(-86_400)
            case .sevenDays: end.addingTimeInterval(-604_800)
            case .thirtyDays: end.addingTimeInterval(-2_592_000)
            }

            let snapshots: [SystemSnapshot]
            if hasPersistentStore {
                _ = try? await metricsStore.flushSnapshots()
                snapshots = (try? await metricsStore.queryRawSnapshots(since: start, until: end)) ?? history
            } else {
                snapshots = history
            }

            let ext = format == .csv ? "csv" : "json"
            let panel = NSSavePanel()
            panel.nameFieldStringValue = MetricsExporter.suggestedFilename(
                tier: tier,
                fileExtension: ext,
                start: start,
                end: end
            )
            panel.allowedContentTypes = format == .csv ? [.commaSeparatedText] : [.json]
            panel.canCreateDirectories = true

            guard panel.runModal() == .OK, let destination = panel.url else {
                return
            }

            do {
                let data: Data
                switch format {
                case .csv:
                    data = Data(MetricsExporter.csv(from: snapshots).utf8)
                case .json:
                    data = try MetricsExporter.exportEnvelopeJSON(
                        snapshots: snapshots,
                        tier: tier,
                        windowStart: start,
                        windowEnd: end,
                        platform: "macos",
                        argusVersion: "0.1.0"
                    )
                }
                try data.write(to: destination, options: .atomic)
                lastActionMessage = "Exported \(snapshots.count) sample(s) to \(destination.lastPathComponent)"
            } catch {
                lastActionMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Homebrew Updates

    func refreshOutdatedPackages() {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        updatesError = nil
        Task {
            defer { isCheckingUpdates = false }
            do {
                let packages = try await homebrewChecker.outdatedPackages()
                outdatedPackages = packages
                lastUpdatesCheck = .now
            } catch let error as CheckError {
                switch error {
                case .brewNotFound:
                    updatesError = "Homebrew (brew) was not found in /opt/homebrew/bin or /usr/local/bin."
                case let .commandFailed(code, message):
                    updatesError = message.isEmpty ? "brew exited with status \(code)." : message
                case let .invalidOutput(message):
                    updatesError = message
                }
            } catch {
                updatesError = error.localizedDescription
            }
        }
    }

    // MARK: - Settings

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
            lastActionMessage = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    func setAnalyticsOptOut(_ optOut: Bool) {
        analyticsOptOut = optOut
        guard hasPersistentStore else { return }
        Task {
            try? await metricsStore.setConfigValue(
                optOut ? "true" : "false",
                forKey: ActiveDevicePing.optOutKey
            )
        }
    }

    /// Switch Calm/Dense density (SYSTEM.md §6) and persist the choice.
    func setDataDensity(_ density: ArgusTheme.DataDensity) {
        dataDensity = density
        guard hasPersistentStore else { return }
        Task {
            try? await metricsStore.setConfigValue(density.rawValue, forKey: Self.uiDensityConfigKey)
        }
    }

    private func loadInitialConfigAndPing() async {
        guard hasPersistentStore else { return }
        let optOut = (try? await metricsStore.configValue(forKey: ActiveDevicePing.optOutKey)) == "true"
        analyticsOptOut = optOut
        if let rawDensity = try? await metricsStore.configValue(forKey: Self.uiDensityConfigKey),
           let density = ArgusTheme.DataDensity(rawValue: rawDensity) {
            dataDensity = density
        }
        if let rawLicense = try? await metricsStore.configValue(forKey: LicenseManager.configKey),
           let decoded = try? LicenseManager.decodeState(from: rawLicense) {
            licenseState = LicenseManager.effectiveState(decoded)
        }
        if let rawBenchmarks = try? await metricsStore.configValue(forKey: BenchmarkAnalyzer.configStorageKey),
           let runs = try? BenchmarkAnalyzer.decodeRuns(rawBenchmarks) {
            savedBenchmarks = runs
            if selectedBaselineID == nil { selectedBaselineID = runs.count > 1 ? runs[1].id : runs.first?.id }
            if selectedCandidateID == nil { selectedCandidateID = runs.first?.id }
        }
        if let rawSpeedTests = try? await metricsStore.configValue(forKey: LocalAIModule.speedTestConfigKey),
           let tests = try? LocalAIModule.decodeSpeedTests(rawSpeedTests) {
            speedTestHistory = tests
        }
        shareUsageWithDevices = (try? await metricsStore.configValue(forKey: UsageModule.shareUsageConfigKey)) == "true"
        let analyticsRaw = try? await metricsStore.configValue(forKey: RemoteEndpointConfig.analyticsEndpointKey)
        let signalingRaw = try? await metricsStore.configValue(forKey: RemoteEndpointConfig.signalingEndpointKey)
        let relayRaw = try? await metricsStore.configValue(forKey: RemoteEndpointConfig.proRelayEndpointKey)
        let endpoints = RemoteEndpointConfig(
            analyticsPingURL: RemoteEndpointConfig.validatedAnalyticsURL(from: analyticsRaw),
            signalingBaseURL: RemoteEndpointConfig.validatedWebSocketBaseURL(from: signalingRaw),
            proRelayBaseURL: RemoteEndpointConfig.validatedWebSocketBaseURL(from: relayRaw)
        )
        remoteEndpoints = endpoints
        _ = await ActiveDevicePing.sendIfDue(
            endpoint: endpoints.analyticsPingURL,
            platform: .macOS,
            readConfig: { [store = metricsStore] key in
                try? await store.configValue(forKey: key)
            },
            writeConfig: { [store = metricsStore] key, value in
                try? await store.setConfigValue(value, forKey: key)
            }
        )
    }

    // MARK: - Benchmarks & Remote Endpoints

    var benchmarkDelta: BenchmarkDelta? {
        guard let baselineID = selectedBaselineID,
              let candidateID = selectedCandidateID,
              baselineID != candidateID,
              let baseline = savedBenchmarks.first(where: { $0.id == baselineID }),
              let candidate = savedBenchmarks.first(where: { $0.id == candidateID }) else {
            return nil
        }
        return BenchmarkAnalyzer.compare(baseline: baseline, candidate: candidate)
    }

    func startBenchmark(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        activeBenchmarkName = trimmed.isEmpty
            ? "Run \(Date().formatted(date: .omitted, time: .shortened))"
            : trimmed
        activeBenchmarkSamples = latestSnapshot.map { [$0] } ?? []
        isRecordingBenchmark = true
        lastActionMessage = "Recording benchmark \"\(activeBenchmarkName)\"…"
    }

    func stopBenchmark() {
        guard isRecordingBenchmark else { return }
        isRecordingBenchmark = false
        let name = activeBenchmarkName
        let samples = activeBenchmarkSamples
        activeBenchmarkSamples = []
        guard let run = BenchmarkAnalyzer.summarize(name: name, snapshots: samples) else {
            lastActionMessage = "No samples captured for benchmark."
            return
        }
        appendBenchmarkRun(run)
        lastActionMessage = "Saved benchmark \"\(run.name)\" (\(run.sampleCount) sample(s))."
    }

    func captureHistoryAsBenchmark(name: String, window: MetricsStore.HistoryWindow) {
        Task {
            guard hasPersistentStore else {
                lastActionMessage = "Persistent SQLite store unavailable."
                return
            }
            _ = try? await metricsStore.flushSnapshots()
            let points = (try? await metricsStore.queryHistory(window: window)) ?? []
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "\(window.rawValue) Snapshot"
                : name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let run = BenchmarkAnalyzer.summarize(name: label, historyPoints: points) else {
                lastActionMessage = "No history buckets available for \(window.rawValue) yet."
                return
            }
            appendBenchmarkRun(run)
            lastActionMessage = "Captured \(window.rawValue) benchmark \"\(run.name)\"."
        }
    }

    func deleteBenchmark(id: UUID) {
        savedBenchmarks.removeAll { $0.id == id }
        if selectedBaselineID == id { selectedBaselineID = savedBenchmarks.dropFirst().first?.id ?? savedBenchmarks.first?.id }
        if selectedCandidateID == id { selectedCandidateID = savedBenchmarks.first?.id }
        persistBenchmarks()
    }

    private func appendBenchmarkRun(_ run: BenchmarkRun) {
        savedBenchmarks.insert(run, at: 0)
        if let currentCandidate = selectedCandidateID {
            selectedBaselineID = currentCandidate
        }
        selectedCandidateID = run.id
        persistBenchmarks()
    }

    private func persistBenchmarks() {
        guard hasPersistentStore,
              let encoded = try? BenchmarkAnalyzer.encodeRuns(savedBenchmarks) else {
            return
        }
        Task {
            try? await metricsStore.setConfigValue(encoded, forKey: BenchmarkAnalyzer.configStorageKey)
        }
    }

    func saveRemoteEndpoints(analytics: String, signaling: String, relay: String) {
        let analyticsTrimmed = analytics.trimmingCharacters(in: .whitespacesAndNewlines)
        let signalingTrimmed = signaling.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayTrimmed = relay.trimmingCharacters(in: .whitespacesAndNewlines)

        let analyticsURL = RemoteEndpointConfig.validatedAnalyticsURL(from: analyticsTrimmed)
        let signalingURL = RemoteEndpointConfig.validatedWebSocketBaseURL(from: signalingTrimmed)
        let relayURL = RemoteEndpointConfig.validatedWebSocketBaseURL(from: relayTrimmed)

        if !analyticsTrimmed.isEmpty && analyticsURL == nil {
            endpointsMessage = "Analytics URL must use https:// (or http:// on localhost)."
            return
        }
        if !signalingTrimmed.isEmpty && signalingURL == nil {
            endpointsMessage = "Signaling URL must use wss:// (or ws:// on localhost)."
            return
        }
        if !relayTrimmed.isEmpty && relayURL == nil {
            endpointsMessage = "Pro Relay URL must use wss:// (or ws:// on localhost)."
            return
        }

        remoteEndpoints = RemoteEndpointConfig(
            analyticsPingURL: analyticsURL,
            signalingBaseURL: signalingURL,
            proRelayBaseURL: relayURL
        )
        endpointsMessage = "Remote endpoints saved."
        guard hasPersistentStore else { return }
        Task {
            try? await metricsStore.setConfigValue(analyticsURL?.absoluteString ?? "", forKey: RemoteEndpointConfig.analyticsEndpointKey)
            try? await metricsStore.setConfigValue(signalingURL?.absoluteString ?? "", forKey: RemoteEndpointConfig.signalingEndpointKey)
            try? await metricsStore.setConfigValue(relayURL?.absoluteString ?? "", forKey: RemoteEndpointConfig.proRelayEndpointKey)
        }
    }

    // MARK: - Alerts & Licensing

    var effectiveLicenseState: LicenseState {
        LicenseManager.effectiveState(licenseState)
    }

    func setAlertRuleEnabled(id: String, enabled: Bool) {
        guard let idx = alertRules.firstIndex(where: { $0.id == id }) else { return }
        let existing = alertRules[idx]
        alertRules[idx] = AlertRule(
            id: existing.id,
            name: existing.name,
            kind: existing.kind,
            sustainedSeconds: existing.sustainedSeconds,
            cooldownSeconds: existing.cooldownSeconds,
            severity: existing.severity,
            isEnabled: enabled
        )
        alertEngine.rules = alertRules
    }

    private func evaluateAlerts(snapshot: SystemSnapshot) {
        let events = alertEngine.evaluate(snapshot: snapshot, ports: ports, now: snapshot.timestamp)
        guard !events.isEmpty else { return }
        recentAlerts.insert(contentsOf: events, at: 0)
        if recentAlerts.count > 20 {
            recentAlerts.removeLast(recentAlerts.count - 20)
        }
        postNotifications(for: events)
    }

    private func postNotifications(for events: [AlertEvent]) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        for event in events {
            let content = UNMutableNotificationContent()
            content.title = "Argus — \(event.title)"
            content.body = event.message
            content.sound = event.severity == .critical ? .defaultCritical : .default
            let request = UNNotificationRequest(identifier: event.id.uuidString, content: content, trigger: nil)
            center.add(request) { _ in }
        }
    }

    func activateLicense(key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isActivatingLicense else { return }
        isActivatingLicense = true
        licenseMessage = nil
        Task {
            defer { isActivatingLicense = false }
            let instanceName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            let result = await LicenseManager.activate(key: trimmed, instanceName: instanceName)
            licenseState = result
            if case .pro = result {
                licenseMessage = "Argus Pro activated (14-day offline grace)."
                if hasPersistentStore, let encoded = try? LicenseManager.encodeState(result) {
                    try? await metricsStore.setConfigValue(encoded, forKey: LicenseManager.configKey)
                }
            } else {
                licenseMessage = "License validation failed — check your key and internet connection."
            }
        }
    }

    func clearLicense() {
        licenseState = .free
        licenseMessage = "Reverted to Argus Free."
        guard hasPersistentStore else { return }
        Task {
            if let encoded = try? LicenseManager.encodeState(.free) {
                try? await metricsStore.setConfigValue(encoded, forKey: LicenseManager.configKey)
            }
        }
    }

    // MARK: - Tier 1 Host Mode

    func setHostMode(enabled: Bool) {
        hostError = nil
        if enabled {
            Task {
                do {
                    await hostServer.setAllowRemoteStop(allowRemoteStop)
                    try await hostServer.start(advertiseBonjour: true)
                    self.isHostModeEnabled = true
                    self.pairingPayload = await hostServer.pairingPayload()
                    self.connectedViewers = await hostServer.connectedClientCount
                    if let snapshot = self.latestSnapshot {
                        await hostServer.broadcast(snapshot: snapshot)
                    }
                    await hostServer.broadcast(ports: self.ports)
                } catch {
                    self.isHostModeEnabled = false
                    self.pairingPayload = nil
                    self.hostError = error.localizedDescription
                }
            }
        } else {
            Task {
                await hostServer.stop()
                self.isHostModeEnabled = false
                self.pairingPayload = nil
                self.connectedViewers = 0
            }
        }
    }

    func setAllowRemoteStop(_ allowed: Bool) {
        allowRemoteStop = allowed
        Task {
            await hostServer.setAllowRemoteStop(allowed)
            if isHostModeEnabled {
                self.pairingPayload = await hostServer.pairingPayload()
            }
        }
    }

    func rotatePairingToken() {
        Task {
            self.pairingPayload = try? await hostServer.rotateToken()
            self.connectedViewers = await hostServer.connectedClientCount
            self.lastActionMessage = "Pairing token rotated — re-pair connected devices."
        }
    }

    func refreshPairingAddresses() {
        guard isHostModeEnabled else { return }
        Task {
            self.pairingPayload = await hostServer.pairingPayload()
            self.connectedViewers = await hostServer.connectedClientCount
        }
    }

    // MARK: - Ports

    /// Stop a listener. UIs confirm inline first (`inlineConfirmStopPID` +
    /// `confirmedSystem: true`); a programmatic call that hits a critical
    /// daemon surfaces the inline confirmation on its row instead of a modal.
    func stopPort(_ entry: PortEntry, confirmedSystem: Bool = false) {
        do {
            try portMonitor.terminate(
                pid: entry.pid,
                processName: entry.processName,
                allowConfirmedSystem: confirmedSystem
            )
            inlineConfirmStopPID = nil
            lastActionMessage = "Sent SIGTERM to \(entry.processName) (:\(entry.port))"
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                let updated = await Task.detached(priority: .utility) { [monitor = portMonitor] in
                    monitor.listeningPorts()
                }.value
                self.ports = updated
            }
        } catch let error as PortMonitor.TerminationError {
            switch error {
            case .confirmationRequired:
                inlineConfirmStopPID = entry.pid
            case let .blocked(reason):
                lastActionMessage = "Blocked: \(reason)"
            case let .signalFailed(code):
                lastActionMessage = "Failed to stop \(entry.processName) (errno \(code))"
            }
        } catch {
            lastActionMessage = error.localizedDescription
        }
    }

    // MARK: - Local AI & Usage (Milestone 9)

    func refreshLocalAI() async {
        let thermal = latestSnapshot?.thermal?.celsius
        let pressure = latestSnapshot?.memory.pressure
        let detail = await localAIModule.sampleDetailed(thermalCelsius: thermal, memoryPressure: pressure)
        localAISnapshot = detail
        if hasPersistentStore, detail.engines.contains(where: \.isReachable) {
            if let modSnap = try? await localAIModule.sample() {
                try? await metricsStore.record(moduleSnapshot: modSnap)
            }
        }
    }

    func refreshUsage() async {
        let summary = await usageModule.sampleDetailed()
        usageSummary = summary
        if hasPersistentStore, summary.todayTokens.totalTokens > 0 {
            if let modSnap = try? await usageModule.sample() {
                try? await metricsStore.record(moduleSnapshot: modSnap)
            }
        }
    }

    func setShareUsageWithDevices(_ enabled: Bool) {
        shareUsageWithDevices = enabled
        guard hasPersistentStore else { return }
        Task {
            try? await metricsStore.setConfigValue(
                enabled ? "true" : "false",
                forKey: UsageModule.shareUsageConfigKey
            )
        }
    }

    func runLocalAISpeedTest(engine: LocalAIEngineKind, model: String) {
        guard engine == .ollama, !isRunningSpeedTest else { return }
        isRunningSpeedTest = true
        lastActionMessage = "Running speed test on \(model)…"
        Task {
            defer { isRunningSpeedTest = false }
            do {
                let result = try await localAIModule.runOllamaSpeedTest(model: model, machineName: hostName)
                speedTestHistory.insert(result, at: 0)
                if hasPersistentStore,
                   let encoded = try? LocalAIModule.encodeSpeedTests(speedTestHistory) {
                    try? await metricsStore.setConfigValue(encoded, forKey: LocalAIModule.speedTestConfigKey)
                }
                lastActionMessage = String(format: "%@: %.1f tok/s · TTFT %.0f ms", model, result.decodeTokPerSec, result.ttftMs)
                await refreshLocalAI()
            } catch {
                lastActionMessage = "Speed test failed for \(model): \(error.localizedDescription)"
            }
        }
    }

    func unloadLocalAIModel(engine: LocalAIEngineKind, model: String) {
        inlineConfirmUnloadModel = nil
        guard engine == .ollama else { return }
        Task {
            do {
                try await localAIModule.unloadOllamaModel(model: model)
                lastActionMessage = "Unloaded \(model)."
                await refreshLocalAI()
            } catch {
                lastActionMessage = "Failed to unload \(model): \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Containers, VMs & Tailnet (Milestone 10)

    func refreshContainers() async {
        let snapshot = await containersModule.sampleDetailed()
        containersSnapshot = snapshot
        if hasPersistentStore, snapshot.runtime != nil,
           let modSnap = try? await containersModule.sample() {
            try? await metricsStore.record(moduleSnapshot: modSnap)
        }
    }

    func startContainer(_ container: ContainerSummary) {
        Task {
            do {
                try await containersModule.startContainer(id: container.fullID)
                lastActionMessage = "Started container \(container.name)."
                await refreshContainers()
            } catch {
                lastActionMessage = "Failed to start \(container.name): \(error.localizedDescription)"
            }
        }
    }

    func stopContainer(_ container: ContainerSummary) {
        inlineConfirmStopContainerID = nil
        Task {
            do {
                try await containersModule.stopContainer(id: container.fullID)
                lastActionMessage = "Stopped container \(container.name)."
                await refreshContainers()
            } catch {
                lastActionMessage = "Failed to stop \(container.name): \(error.localizedDescription)"
            }
        }
    }

    func restartContainer(_ container: ContainerSummary) {
        Task {
            do {
                try await containersModule.restartContainer(id: container.fullID)
                lastActionMessage = "Restarted container \(container.name)."
                await refreshContainers()
            } catch {
                lastActionMessage = "Failed to restart \(container.name): \(error.localizedDescription)"
            }
        }
    }

    func loadContainerLogs(_ container: ContainerSummary) {
        containerLogsText = "Loading logs…"
        containerLogsTarget = container
        Task {
            do {
                containerLogsText = try await containersModule.tailLogs(id: container.fullID, lines: 120)
            } catch {
                containerLogsText = "Failed to load logs: \(error.localizedDescription)"
            }
        }
    }

    func refreshVMs() async {
        let snapshot = await vmsModule.sampleDetailed()
        vmsSnapshot = snapshot
        if hasPersistentStore, !snapshot.availableProviders.isEmpty,
           let modSnap = try? await vmsModule.sample() {
            try? await metricsStore.record(moduleSnapshot: modSnap)
        }
    }

    func startVM(_ vm: VMSummary) {
        Task {
            do {
                try await vmsModule.startVM(vm)
                lastActionMessage = "Started VM \(vm.name)."
                await refreshVMs()
            } catch {
                lastActionMessage = "Failed to start VM \(vm.name): \(error.localizedDescription)"
            }
        }
    }

    func stopVM(_ vm: VMSummary) {
        inlineConfirmStopVMID = nil
        Task {
            do {
                try await vmsModule.stopVM(vm)
                lastActionMessage = "Stopped VM \(vm.name)."
                await refreshVMs()
            } catch {
                lastActionMessage = "Failed to stop VM \(vm.name): \(error.localizedDescription)"
            }
        }
    }

    func refreshTailnet() async {
        guard let executable = tailscaleRunner.resolveExecutable(),
              let (stdout, exitCode) = try? await tailscaleRunner.run(executablePath: executable, arguments: ["status", "--json"]),
              exitCode == 0,
              let snapshot = try? TailnetModule.parseStatusJSON(Data(stdout.utf8)) else {
            return
        }
        tailnetSnapshot = snapshot
        if hasPersistentStore, let modSnap = try? await tailnetModule.sample() {
            try? await metricsStore.record(moduleSnapshot: modSnap)
        }
    }

    func copySSHCommand(for peer: TailnetPeer) {
        let command = TailnetModule.sshCommand(for: peer)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        lastActionMessage = "Copied: \(command)"
    }

    func openScreenSharing(for peer: TailnetPeer) {
        guard let url = TailnetModule.screenSharingURL(for: peer) else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Screenshot seeding (Milestone 8)

    /// Populate plausible, uneven demo telemetry so `--render-screenshots`
    /// captures honest-looking light/dark shots (TASTE.md §2: no `99.9%`).
    func seedDemoSnapshotForScreenshots() {
        let now = Date()
        let totalBytes = UInt64(17_179_869_184) // 16.0 GB
        let cpuSeries: [Double] = [
            18.3, 22.1, 31.7, 24.6, 19.8, 27.4, 21.2, 29.5, 23.8, 25.1,
            17.6, 28.3, 24.6, 20.9, 26.7, 22.4, 30.2, 23.5, 25.9, 24.6,
        ]

        var samples: [SystemSnapshot] = []
        for (offset, cpu) in cpuSeries.enumerated() {
            let usedBytes = UInt64((11.2 + Double(offset % 5) * 0.08) * 1_073_741_824)
            let timestamp = now.addingTimeInterval(Double(offset - cpuSeries.count + 1))
            let gpu = GpuMetrics(usagePercent: 8.4 + Double(offset % 7) * 1.7)
            let thermal = ThermalReading(sensor: "CPU", celsius: 45.8 + Double(offset % 4) * 0.6)
            let network = NetworkThroughput(
                bytesPerSecondIn: 2_200_000 + offset * 91_000,
                bytesPerSecondOut: 380_000 + offset * 3_300
            )
            let memory = MemoryMetrics(totalBytes: totalBytes, usedBytes: usedBytes, pressure: .nominal)
            samples.append(
                SystemSnapshot(
                    timestamp: timestamp,
                    cpu: CpuMetrics(usagePercent: cpu),
                    memory: memory,
                    gpu: gpu,
                    thermal: thermal,
                    network: network
                )
            )
        }
        history = samples

        let latestGPU = GpuMetrics(usagePercent: 14.2)
        let latestThermal = ThermalReading(sensor: "CPU", celsius: 47.2)
        let latestNetwork = NetworkThroughput(
            bytesPerSecondIn: 3_565_158,  // 3.40 MB/s
            bytesPerSecondOut: 421_888    // 412.0 KB/s
        )
        let latestMemory = MemoryMetrics(
            totalBytes: totalBytes,
            usedBytes: 12_240_526_479, // 11.4 of 16.0 GB
            pressure: .nominal
        )
        latestSnapshot = SystemSnapshot(
            timestamp: now,
            cpu: CpuMetrics(usagePercent: 24.6),
            memory: latestMemory,
            gpu: latestGPU,
            thermal: latestThermal,
            network: latestNetwork
        )

        ports = [
            PortEntry(port: 5173, transport: .tcp, pid: 52_044, processName: "vite", project: "argus-mockup"),
            PortEntry(port: 3000, transport: .tcp, pid: 48_211, processName: "next-server", project: "argus-site"),
            PortEntry(port: 8000, transport: .tcp, pid: 3_390, processName: "uvicorn", project: "thesis-ml"),
        ]

        let qwenModel = LocalAIResidentModel(
            id: "http://127.0.0.1:11434/qwen3:14b",
            name: "qwen3:14b",
            quant: "Q4_K_M",
            sizeBytes: 9_234_179_686,
            vramBytes: 9_234_179_686,
            contextLength: 32_768,
            contextUsed: 11_420,
            engine: .ollama
        )
        let ollamaStatus = LocalAIEngineStatus(
            id: "ollama",
            engine: .ollama,
            endpoint: "http://127.0.0.1:11434",
            isReachable: true,
            models: [qwenModel],
            decodeTokPerSec: 81.4,
            prefillTokPerSec: 1_240.5,
            ttftMs: 142,
            promptCacheHitRatio: 0.78,
            tokensPerJoule: nil,
            bottleneck: .none
        )
        localAISnapshot = LocalAISnapshot(
            timestamp: now,
            engines: [ollamaStatus],
            primaryDecodeTokPerSec: 81.4,
            totalVramBytes: 9_234_179_686,
            activeModelCount: 1,
            bottleneckSummary: nil
        )
        speedTestHistory = [
            LocalAISpeedTestResult(
                id: UUID(),
                timestamp: now.addingTimeInterval(-360),
                engine: .ollama,
                model: "qwen3:14b",
                machineName: hostName,
                decodeTokPerSec: 81.4,
                prefillTokPerSec: 1_240.5,
                ttftMs: 142,
                promptTokens: 28,
                outputTokens: 64
            ),
        ]
        usageSummary = UsageSummary(
            timestamp: now,
            todayTokens: TokenCounts(inputTokens: 184_200, outputTokens: 29_400, cacheReadTokens: 612_000, cacheWriteTokens: 48_300),
            todayCostUSD: 4.82,
            sevenDayCostUSD: 28.40,
            thirtyDayCostUSD: 94.15,
            localTokens: 320_000,
            cloudTokens: 873_900,
            estimatedLocalSavingsUSD: 0.96,
            byDay: [
                DailyUsageBucket(id: "d1", date: "2026-12-23", agent: .claudeCode, project: "argus-tool", model: "claude-sonnet-4", tokens: TokenCounts(inputTokens: 90_000, outputTokens: 14_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 3.12),
                DailyUsageBucket(id: "d2", date: "2026-12-24", agent: .codex, project: "argus-tool", model: "codex-mini", tokens: TokenCounts(inputTokens: 110_000, outputTokens: 18_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 4.65),
                DailyUsageBucket(id: "d3", date: "2026-12-25", agent: .claudeCode, project: "thesis-ml", model: "claude-sonnet-4", tokens: TokenCounts(inputTokens: 70_000, outputTokens: 11_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 2.40),
                DailyUsageBucket(id: "d4", date: "2026-12-26", agent: .claudeCode, project: "argus-tool", model: "claude-sonnet-4", tokens: TokenCounts(inputTokens: 140_000, outputTokens: 21_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 5.18),
                DailyUsageBucket(id: "d5", date: "2026-12-27", agent: .geminiCLI, project: "argus-site", model: "gemini-2.5-pro", tokens: TokenCounts(inputTokens: 85_000, outputTokens: 12_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 3.90),
                DailyUsageBucket(id: "d6", date: "2026-12-28", agent: .claudeCode, project: "argus-tool", model: "claude-sonnet-4", tokens: TokenCounts(inputTokens: 125_000, outputTokens: 19_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 4.33),
                DailyUsageBucket(id: "d7", date: "2026-12-29", agent: .claudeCode, project: "argus-tool", model: "claude-sonnet-4", tokens: TokenCounts(inputTokens: 184_200, outputTokens: 29_400, cacheReadTokens: 612_000, cacheWriteTokens: 48_300), estimatedCostUSD: 4.82),
            ],
            byProject: [
                ProjectUsageSummary(id: "argus-tool", project: "argus-tool", tokens: TokenCounts(inputTokens: 650_000, outputTokens: 101_400, cacheReadTokens: 612_000, cacheWriteTokens: 48_300), estimatedCostUSD: 22.10, agents: [.claudeCode, .codex]),
                ProjectUsageSummary(id: "argus-site", project: "argus-site", tokens: TokenCounts(inputTokens: 85_000, outputTokens: 12_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 3.90, agents: [.geminiCLI]),
                ProjectUsageSummary(id: "thesis-ml", project: "thesis-ml", tokens: TokenCounts(inputTokens: 70_000, outputTokens: 11_000, cacheReadTokens: 0, cacheWriteTokens: 0), estimatedCostUSD: 2.40, agents: [.claudeCode]),
            ],
            quotaWindows: []
        )

        containersSnapshot = ContainersSnapshot(
            timestamp: now,
            runtime: .orbStack,
            socketPath: "~/.orbstack/run/docker.sock",
            containers: [
                ContainerSummary(id: "a4f91c2e7b10", fullID: "a4f91c2e7b10deadbeef", name: "postgres-dev", image: "postgres:17-alpine", runtime: .orbStack, state: .running, statusText: "Up 4 days", ports: [ContainerPortMapping(hostPort: 5432, containerPort: 5432, transport: "tcp")], createdAt: now.addingTimeInterval(-345_600), cpuPercent: nil, memoryBytes: nil),
                ContainerSummary(id: "9e2b77d01f44", fullID: "9e2b77d01f44deadbeef", name: "redis-cache", image: "redis:7.4-alpine", runtime: .orbStack, state: .running, statusText: "Up 4 days", ports: [ContainerPortMapping(hostPort: 6379, containerPort: 6379, transport: "tcp")], createdAt: now.addingTimeInterval(-345_600), cpuPercent: nil, memoryBytes: nil),
                ContainerSummary(id: "31d84a66c009", fullID: "31d84a66c009deadbeef", name: "worker-eval", image: "ghcr.io/argus/eval:latest", runtime: .orbStack, state: .exited, statusText: "Exited (0) 2 hours ago", ports: [], createdAt: now.addingTimeInterval(-72_000), cpuPercent: nil, memoryBytes: nil),
            ],
            runningCount: 2,
            stoppedCount: 1
        )
        vmsSnapshot = VMsSnapshot(
            timestamp: now,
            vms: [
                VMSummary(id: "ubuntu-2404", name: "ubuntu-2404", provider: .lima, state: .running, cpus: 4, memoryBytes: 8_589_934_592, diskBytes: 42_949_672_960, address: "192.168.105.4"),
                VMSummary(id: "win11-dev", name: "win11-dev", provider: .utm, state: .stopped, cpus: 6, memoryBytes: 12_884_901_888, diskBytes: 85_899_345_920, address: nil),
            ],
            runningCount: 1,
            stoppedCount: 1,
            availableProviders: [.lima, .utm]
        )
        tailnetSnapshot = TailnetSnapshot(
            timestamp: now,
            backendState: "Running",
            tailnetName: "jerin.ts.net",
            selfNode: TailnetPeer(id: "self", hostName: hostName, dnsName: "air.jerin.ts.net", os: "macOS", tailscaleIPs: ["100.88.12.5"], isOnline: true, isSelf: true, isExitNode: false, isExitNodeOption: false, path: .selfNode, relayRegion: nil, latencyMs: nil, keyExpiry: nil, hasArgus: true),
            peers: [
                TailnetPeer(id: "p1", hostName: "studio-m4", dnsName: "studio.jerin.ts.net", os: "macOS", tailscaleIPs: ["100.88.12.14"], isOnline: true, isSelf: false, isExitNode: false, isExitNodeOption: true, path: .direct, relayRegion: nil, latencyMs: 2.4, keyExpiry: now.addingTimeInterval(86_400 * 48), hasArgus: true),
                TailnetPeer(id: "p2", hostName: "arch-box", dnsName: "arch.jerin.ts.net", os: "linux", tailscaleIPs: ["100.88.12.27"], isOnline: true, isSelf: false, isExitNode: false, isExitNodeOption: false, path: .derp, relayRegion: "fra", latencyMs: 18.6, keyExpiry: now.addingTimeInterval(86_400 * 9), hasArgus: true),
                TailnetPeer(id: "p3", hostName: "nas-backup", dnsName: "nas.jerin.ts.net", os: "linux", tailscaleIPs: ["100.88.12.31"], isOnline: false, isSelf: false, isExitNode: false, isExitNodeOption: false, path: .offline, relayRegion: nil, latencyMs: nil, keyExpiry: nil, hasArgus: false),
            ],
            onlineCount: 2,
            directCount: 1,
            derpCount: 1
        )
    }
}

/// Byte/rate formatting helpers shared across macOS views.
enum TelemetryFormat {
    static func bytesPerSecond(_ bytes: Int) -> String {
        let value = Double(max(bytes, 0))
        if value < 1024 {
            return "\(Int(value)) B/s"
        } else if value < 1_048_576 {
            return String(format: "%.1f KB/s", value / 1024)
        } else {
            return String(format: "%.2f MB/s", value / 1_048_576)
        }
    }

    static func gigabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f GB", Double(bytes) / 1_073_741_824)
    }

    static func memoryPercent(_ memory: MemoryMetrics) -> Double {
        guard memory.totalBytes > 0 else { return 0 }
        return min(max(Double(memory.usedBytes) / Double(memory.totalBytes) * 100.0, 0), 100)
    }

    /// Relative time under 1 h (`12 s ago`, `4 min ago`), absolute after (SYSTEM.md §5).
    static func relativeTime(from date: Date, now: Date = .now) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 {
            return "\(Int(seconds)) s ago"
        }
        let minutes = Int(seconds / 60)
        if minutes < 60 {
            return "\(minutes) min ago"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Uptime for the Overview status line (`up 12 d`, `up 3 hr 5 min`).
    static func uptime(from start: Date, now: Date = .now) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 2
        let text = formatter.string(from: max(0, now.timeIntervalSince(start))) ?? "0m"
        return "up \(text)"
    }
}
