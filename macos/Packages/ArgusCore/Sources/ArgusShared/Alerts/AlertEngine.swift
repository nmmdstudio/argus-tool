import Foundation

/// Sustained-threshold alerting shared by macOS and iOS (ROADMAP M6, Phase 3).
///
/// An `AlertEngine` is a value-type state machine: feed it each new
/// `SystemSnapshot` (plus the current listening ports) and it emits
/// `AlertEvent`s when a rule's metric has breached its threshold for
/// `sustainedSeconds`, subject to `cooldownSeconds` between repeat fires.
/// Recovery below the threshold immediately resets the sustained timer.

// MARK: - Vocabulary

public enum AlertSeverity: String, Sendable, Equatable, Codable {
    case warning, critical
}

/// What a rule watches, including its threshold where applicable.
public enum AlertMetricKind: Sendable, Equatable, Codable {
    /// CPU utilization at or above `thresholdPercent` (0–100).
    case highCPU(thresholdPercent: Double)
    /// Memory in use at or above `thresholdPercent` of total (0–100).
    case highMemory(thresholdPercent: Double)
    /// `MemoryMetrics.pressure == .critical`.
    case memoryPressureCritical
    /// Any thermal reading at or above `thresholdCelsius`.
    case highThermal(thresholdCelsius: Double)
    /// At least 2 distinct PIDs bound to the same `(transport, port)`.
    case duplicatePort
}

// MARK: - Rule

public struct AlertRule: Identifiable, Sendable, Equatable, Codable {
    public let id: String
    public let name: String
    public let kind: AlertMetricKind
    /// How long the metric must breach before the alert fires.
    public let sustainedSeconds: TimeInterval
    /// Minimum interval between repeat fires while the breach continues.
    public let cooldownSeconds: TimeInterval
    public let severity: AlertSeverity
    public let isEnabled: Bool

    public init(
        id: String,
        name: String,
        kind: AlertMetricKind,
        sustainedSeconds: TimeInterval,
        cooldownSeconds: TimeInterval,
        severity: AlertSeverity,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.sustainedSeconds = sustainedSeconds
        self.cooldownSeconds = cooldownSeconds
        self.severity = severity
        self.isEnabled = isEnabled
    }

    /// The shipped defaults (ROADMAP M6 / TODO.md Phase 3 thresholds).
    public static let defaults: [AlertRule] = [
        AlertRule(
            id: "high-cpu",
            name: "High CPU",
            kind: .highCPU(thresholdPercent: 90),
            sustainedSeconds: 30,
            cooldownSeconds: 300,
            severity: .warning
        ),
        AlertRule(
            id: "high-memory",
            name: "High Memory",
            kind: .highMemory(thresholdPercent: 90),
            sustainedSeconds: 30,
            cooldownSeconds: 300,
            severity: .warning
        ),
        AlertRule(
            id: "memory-pressure-critical",
            name: "Critical Memory Pressure",
            kind: .memoryPressureCritical,
            sustainedSeconds: 10,
            cooldownSeconds: 300,
            severity: .critical
        ),
        AlertRule(
            id: "high-thermal",
            name: "High Thermal",
            kind: .highThermal(thresholdCelsius: 85),
            sustainedSeconds: 15,
            cooldownSeconds: 300,
            severity: .critical
        ),
        AlertRule(
            id: "duplicate-port",
            name: "Duplicate Port Binding",
            kind: .duplicatePort,
            sustainedSeconds: 0,
            cooldownSeconds: 300,
            severity: .warning
        ),
    ]
}

// MARK: - Event

public struct AlertEvent: Identifiable, Sendable, Equatable, Codable {
    public let id: UUID
    public let ruleID: String
    public let title: String
    public let message: String
    public let severity: AlertSeverity
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        ruleID: String,
        title: String,
        message: String,
        severity: AlertSeverity,
        timestamp: Date
    ) {
        self.id = id
        self.ruleID = ruleID
        self.title = title
        self.message = message
        self.severity = severity
        self.timestamp = timestamp
    }
}

// MARK: - Engine

public struct AlertEngine: Sendable {
    /// The active rule set; callers may swap rules at runtime (Settings UI).
    public var rules: [AlertRule]

    /// Per-rule instant the current breach started (`ruleID` → first breach sample).
    private var breachStartedAt: [String: Date] = [:]
    /// Per-rule instant of the last fired event, driving `cooldownSeconds`.
    private var lastFiredAt: [String: Date] = [:]

    public init(rules: [AlertRule] = AlertRule.defaults) {
        self.rules = rules
    }

    /// Evaluate one cycle and return every event that fires.
    ///
    /// A rule fires only when it is enabled, the metric is breaching now, the
    /// breach has lasted at least `sustainedSeconds`, and `cooldownSeconds`
    /// has elapsed since the last fire. Breach timers clear the moment a
    /// metric recovers or a rule is disabled, so the next breach starts fresh.
    /// `now` defaults to the snapshot's own timestamp.
    public mutating func evaluate(
        snapshot: SystemSnapshot,
        ports: [PortEntry] = [],
        now: Date? = nil
    ) -> [AlertEvent] {
        let at = now ?? snapshot.timestamp
        let conflicts = Self.portConflicts(in: ports)
        var events: [AlertEvent] = []

        for rule in rules {
            guard rule.isEnabled else {
                breachStartedAt[rule.id] = nil
                continue
            }

            guard Self.isBreaching(rule.kind, snapshot: snapshot, conflict: conflicts.first) else {
                breachStartedAt[rule.id] = nil  // recovered: reset the sustained timer
                continue
            }

            let startedAt = breachStartedAt[rule.id] ?? at
            breachStartedAt[rule.id] = startedAt
            guard at.timeIntervalSince(startedAt) >= rule.sustainedSeconds else { continue }

            if let lastFired = lastFiredAt[rule.id],
               at.timeIntervalSince(lastFired) < rule.cooldownSeconds {
                continue  // still breaching, but inside the cooldown window
            }

            lastFiredAt[rule.id] = at
            events.append(
                AlertEvent(
                    ruleID: rule.id,
                    title: Self.title(for: rule.kind),
                    message: Self.message(for: rule, snapshot: snapshot, conflict: conflicts.first),
                    severity: rule.severity,
                    timestamp: at
                )
            )
        }
        return events
    }
}

// MARK: - Breach detection & presentation

extension AlertEngine {
    /// One `(transport, port)` binding claimed by ≥2 distinct PIDs.
    private struct PortConflict: Sendable, Equatable {
        let transport: PortEntry.Transport
        let port: UInt16
        let pids: Set<Int32>
    }

    private static func portConflicts(in ports: [PortEntry]) -> [PortConflict] {
        var pidsByBinding: [String: Set<Int32>] = [:]
        var bindingDetails: [String: (transport: PortEntry.Transport, port: UInt16)] = [:]

        for entry in ports {
            let key = "\(entry.transport.rawValue):\(entry.port)"
            pidsByBinding[key, default: []].insert(entry.pid)
            bindingDetails[key] = (entry.transport, entry.port)
        }

        return pidsByBinding
            .filter { $0.value.count >= 2 }
            .compactMap { key, pids in
                guard let details = bindingDetails[key] else { return nil }
                return PortConflict(transport: details.transport, port: details.port, pids: pids)
            }
    }

    private static func isBreaching(
        _ kind: AlertMetricKind,
        snapshot: SystemSnapshot,
        conflict: PortConflict?
    ) -> Bool {
        switch kind {
        case let .highCPU(thresholdPercent):
            return snapshot.cpu.usagePercent >= thresholdPercent

        case let .highMemory(thresholdPercent):
            guard snapshot.memory.totalBytes > 0 else { return false }
            let usedPercent = Double(snapshot.memory.usedBytes) / Double(snapshot.memory.totalBytes) * 100
            return usedPercent >= thresholdPercent

        case .memoryPressureCritical:
            return snapshot.memory.pressure == .critical

        case let .highThermal(thresholdCelsius):
            // No reading means no claim of a breach — never alert on absence.
            return snapshot.thermal.map { $0.celsius >= thresholdCelsius } ?? false

        case .duplicatePort:
            return conflict != nil
        }
    }

    private static func title(for kind: AlertMetricKind) -> String {
        switch kind {
        case .highCPU: "High CPU usage"
        case .highMemory: "High memory usage"
        case .memoryPressureCritical: "Critical memory pressure"
        case .highThermal: "High temperature"
        case .duplicatePort: "Duplicate port binding"
        }
    }

    private static func message(
        for rule: AlertRule,
        snapshot: SystemSnapshot,
        conflict: PortConflict?
    ) -> String {
        switch rule.kind {
        case let .highCPU(thresholdPercent):
            return "\(Int(snapshot.cpu.usagePercent.rounded()))% CPU — at or above "
                + "\(Int(thresholdPercent))% for \(Int(rule.sustainedSeconds))s."

        case let .highMemory(thresholdPercent):
            let usedPercent = snapshot.memory.totalBytes > 0
                ? Double(snapshot.memory.usedBytes) / Double(snapshot.memory.totalBytes) * 100
                : 0
            return "\(Int(usedPercent.rounded()))% of memory in use — at or above "
                + "\(Int(thresholdPercent))% for \(Int(rule.sustainedSeconds))s."

        case .memoryPressureCritical:
            return "Memory pressure is critical — sustained for \(Int(rule.sustainedSeconds))s."

        case let .highThermal(thresholdCelsius):
            let reading = snapshot.thermal
            let sensor = reading?.sensor ?? "Sensor"
            let celsius = reading?.celsius ?? thresholdCelsius
            return "\(sensor) at \(Int(celsius.rounded()))°C — at or above "
                + "\(Int(thresholdCelsius))°C for \(Int(rule.sustainedSeconds))s."

        case .duplicatePort:
            guard let conflict else { return "Port conflict detected." }
            let pids = conflict.pids.sorted().map(String.init).joined(separator: ", ")
            return "\(conflict.pids.count) processes (pids \(pids)) are bound to "
                + "\(conflict.transport.rawValue) port \(conflict.port)."
        }
    }
}
