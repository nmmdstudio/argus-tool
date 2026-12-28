import ArgusCore
import Foundation
import Observation

/// Central @MainActor runtime shared by the menu-bar popover, status item, and dashboard window (ADR-001).
@MainActor
@Observable
final class AppRuntime {
    var latestSnapshot: SystemSnapshot?
    var history: [SystemSnapshot] = []
    var ports: [PortEntry] = []

    var isHostModeEnabled: Bool = false
    var allowRemoteStop: Bool = false
    var pairingPayload: PairingPayload?
    var connectedViewers: Int = 0
    var hostError: String?

    var pendingSystemStop: PortEntry?
    var lastActionMessage: String?

    private let bus = CollectorBus(collectors: [
        CpuMemoryCollector(),
        GpuNpuThermalCollector(),
        NetworkBrightnessCollector(),
    ])
    private let portMonitor = PortMonitor()
    private let hostServer = HostSyncServer()

    private var telemetryTask: Task<Void, Never>?
    private var portTask: Task<Void, Never>?
    private var hasStarted = false
    private let maxHistoryCount = 300 // 5 minutes at 1s cadence

    var menuBarSummary: String {
        guard let snap = latestSnapshot else {
            return "Argus"
        }
        let cpu = Int(snap.cpu.usagePercent.rounded())
        let memPct = snap.memory.totalBytes > 0
            ? Int((Double(snap.memory.usedBytes) / Double(snap.memory.totalBytes) * 100.0).rounded())
            : 0
        return "CPU \(cpu)% · RAM \(memPct)%"
    }

    var pairingJSON: String? {
        try? pairingPayload?.encodeCompactJSON()
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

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
                if self.isHostModeEnabled {
                    await self.hostServer.broadcast(snapshot: snapshot)
                    self.connectedViewers = await self.hostServer.connectedClientCount
                }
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
    }

    func shutdown() {
        telemetryTask?.cancel()
        portTask?.cancel()
        telemetryTask = nil
        portTask = nil
        Task { await hostServer.stop() }
    }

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

    func refreshPairingAddresses() {
        guard isHostModeEnabled else { return }
        Task {
            self.pairingPayload = await hostServer.pairingPayload()
            self.connectedViewers = await hostServer.connectedClientCount
        }
    }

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
