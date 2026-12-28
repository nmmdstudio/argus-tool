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

    // Alerts & Pro Licensing (Phase 5)
    var alertRules: [AlertRule] = AlertRule.defaults
    var recentAlerts: [AlertEvent] = []
    var licenseState: LicenseState = .free
    var isActivatingLicense: Bool = false
    var licenseMessage: String?

    // User actions & alerts
    var pendingSystemStop: PortEntry?
    var lastActionMessage: String?

    private let bus = CollectorBus(collectors: [
        CpuMemoryCollector(),
        GpuNpuThermalCollector(),
        NetworkBrightnessCollector(),
    ])
    private let portMonitor = PortMonitor()
    private let hostServer = HostSyncServer()
    private let homebrewChecker = HomebrewChecker()
    private let metricsStore: MetricsStore
    private let hasPersistentStore: Bool
    private var alertEngine = AlertEngine()

    private var telemetryTask: Task<Void, Never>?
    private var portTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var maintenanceTask: Task<Void, Never>?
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
            await loadInitialConfigAndPing()
            await refreshStoreStats()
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
        telemetryTask = nil
        portTask = nil
        flushTask = nil
        maintenanceTask = nil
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
            return
        }
        do {
            _ = try await metricsStore.flushSnapshots()
            historyPoints = try await metricsStore.queryHistory(window: window)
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

    private func loadInitialConfigAndPing() async {
        guard hasPersistentStore else { return }
        let optOut = (try? await metricsStore.configValue(forKey: ActiveDevicePing.optOutKey)) == "true"
        analyticsOptOut = optOut
        if let rawLicense = try? await metricsStore.configValue(forKey: LicenseManager.configKey),
           let decoded = try? LicenseManager.decodeState(from: rawLicense) {
            licenseState = LicenseManager.effectiveState(decoded)
        }
        _ = await ActiveDevicePing.sendIfDue(
            endpoint: nil,
            platform: .macOS,
            readConfig: { [store = metricsStore] key in
                try? await store.configValue(forKey: key)
            },
            writeConfig: { [store = metricsStore] key, value in
                try? await store.setConfigValue(value, forKey: key)
            }
        )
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

    func stopPort(_ entry: PortEntry, confirmedSystem: Bool = false) {
        do {
            try portMonitor.terminate(
                pid: entry.pid,
                processName: entry.processName,
                allowConfirmedSystem: confirmedSystem
            )
            pendingSystemStop = nil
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
                pendingSystemStop = entry
            case let .blocked(reason):
                lastActionMessage = "Blocked: \(reason)"
            case let .signalFailed(code):
                lastActionMessage = "Failed to stop \(entry.processName) (errno \(code))"
            }
        } catch {
            lastActionMessage = error.localizedDescription
        }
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
}
