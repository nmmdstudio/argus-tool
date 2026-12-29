import Foundation

/// Whether a workstation module can currently produce samples (ADR-0007).
///
/// `needsPermission` names what is missing (e.g. "Full Disk Access"); the UI
/// shows it verbatim next to a Fix action — never a generic "unavailable".
public enum ModuleAvailability: Sendable, Equatable, Codable {
    case available
    case notInstalled
    case needsPermission(String)
}

/// Risk class of a module action (ADR-0007). The raw values are cross-platform
/// wire strings; `local-write` is hyphenated on the wire.
public enum ModuleActionRisk: String, Sendable, Equatable, Codable {
    case read
    case localWrite = "local-write"
    case destructive
}

/// One action a workstation module exposes (ADR-0007). `targetRequired` marks
/// actions that operate on a specific target (a model, container, VM, cache)
/// and must therefore confirm inline naming that target.
public struct ModuleActionDescriptor: Identifiable, Sendable, Equatable, Codable {
    public var id: String
    public var title: String
    public var risk: ModuleActionRisk
    public var targetRequired: Bool

    public init(id: String, title: String, risk: ModuleActionRisk, targetRequired: Bool) {
        self.id = id
        self.title = title
        self.risk = risk
        self.targetRequired = targetRequired
    }
}

/// One metric value inside a `ModuleSnapshot`. Encodes as a typed single-key
/// object on the wire (sync-v1 §6.1): `{"number": 81.4}`, `{"text": "…"}`,
/// `{"bool": true}` — exactly one key, no wrapper. The conformance is hand
/// written because Swift's synthesized enum encoding nests the payload
/// (`{"number": {"_0": 81.4}}`), which must not become cross-platform wire
/// surface.
public enum ModuleMetricValue: Sendable, Equatable {
    case number(Double)
    case text(String)
    case bool(Bool)
}

extension ModuleMetricValue: Codable {
    private enum CodingKeys: String, CodingKey {
        case number, text, bool
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try container.decodeIfPresent(Double.self, forKey: .number) {
            self = .number(value)
        } else if let value = try container.decodeIfPresent(String.self, forKey: .text) {
            self = .text(value)
        } else if let value = try container.decodeIfPresent(Bool.self, forKey: .bool) {
            self = .bool(value)
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "ModuleMetricValue must be {\"number\"|\"text\"|\"bool\"} exactly once"
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .number(let value): try container.encode(value, forKey: .number)
        case .text(let value): try container.encode(value, forKey: .text)
        case .bool(let value): try container.encode(value, forKey: .bool)
        }
    }
}

/// One point-in-time reading of a workstation module (ADR-0007): sampled on
/// the collector bus every `sampleInterval`, shown in the module's UI section,
/// persisted to `module_samples` (v2.sql), and shipped inside the optional
/// `modules` object of sync-v1 `snapshot` frames.
public struct ModuleSnapshot: Sendable, Equatable, Codable {
    /// Locked `ARCHITECTURE.md` §10 id: "localai", "usage", "containers",
    /// "vms", "tailnet", "workstation", "storage", "digest".
    public var moduleID: String
    public var timestamp: Date
    /// Short health word, e.g. "ok" / "warn" / "down" — status is text first
    /// (SYSTEM.md §4), never colour-only.
    public var status: String
    /// One-line human summary for the section header,
    /// e.g. "Ollama · qwen3:14b · 81.4 tok/s".
    public var summary: String
    /// camelCase metric keys mapped to typed values,
    /// e.g. "decodeTokPerSec" -> .number(81.4).
    public var metrics: [String: ModuleMetricValue]

    public init(
        moduleID: String,
        timestamp: Date,
        status: String,
        summary: String,
        metrics: [String: ModuleMetricValue]
    ) {
        self.moduleID = moduleID
        self.timestamp = timestamp
        self.status = status
        self.summary = summary
        self.metrics = metrics
    }
}

/// One user-visible module event (alert, state change, action outcome) feeding
/// the Alerts panel and the Weekly digest; persisted to `events` (v2.sql).
public struct WorkstationEvent: Identifiable, Sendable, Equatable, Codable {
    public var id: UUID
    public var timestamp: Date
    /// Owning module id (`ARCHITECTURE.md` §10 set).
    public var moduleID: String
    /// Closed lowercase kind, e.g. "engine-restarted" / "cert-expiring".
    public var kind: String
    /// Human sentence shown as-is, e.g. "iOS dist cert expires in 9 days".
    public var text: String

    public init(
        id: UUID,
        timestamp: Date,
        moduleID: String,
        kind: String,
        text: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.moduleID = moduleID
        self.kind = kind
        self.text = text
    }
}
