import Foundation

/// CSV/JSON export of historical metrics with identical columns across platforms
/// (ARCHITECTURE.md §5), so external analysis scripts work unchanged on files from
/// both the macOS and Windows builds.
public enum MetricsExporter {
    /// CSV column order.
    /// TODO(M0): Lock to `shared/specs/export-v1.md` the moment it is written;
    /// the Windows build must emit the exact same header.
    public static let csvColumns: [String] = [
        "timestamp",
        "cpu_usage_percent",
        "memory_used_bytes",
        "memory_total_bytes",
        "memory_pressure",
        "gpu_usage_percent",
        "npu_usage_percent",
        "thermal_celsius",
        "net_down_bytes_per_sec",
        "net_up_bytes_per_sec",
        "display_brightness",
    ]

    /// Render snapshots as CSV (header row first, trailing newline, UTC timestamps).
    public static func csv(from snapshots: [SystemSnapshot]) -> String {
        let dates = ISO8601DateFormatter() // 1970-01-01T00:00:00Z
        var lines = [csvColumns.joined(separator: ",")]
        for snapshot in snapshots {
            lines.append(row(for: snapshot, dates: dates))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Render snapshots as JSON (ISO-8601 timestamps, sorted keys).
    public static func json(from snapshots: [SystemSnapshot]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshots)
    }

    private static func row(for snapshot: SystemSnapshot, dates: ISO8601DateFormatter) -> String {
        let fields: [String] = [
            dates.string(from: snapshot.timestamp),
            "\(snapshot.cpu.usagePercent)",
            "\(snapshot.memory.usedBytes)",
            "\(snapshot.memory.totalBytes)",
            snapshot.memory.pressure.rawValue,
            snapshot.gpu.map { "\($0.usagePercent)" } ?? "",
            snapshot.npu.map { "\($0.usagePercent)" } ?? "",
            snapshot.thermal.map { "\($0.celsius)" } ?? "",
            "\(snapshot.network.bytesPerSecondIn)",
            "\(snapshot.network.bytesPerSecondOut)",
            snapshot.brightness.map { "\($0.level)" } ?? "",
        ]
        // TODO(M1): add an escaping/quoting rule if any field can ever contain a
        // comma (none can today — all fields are numeric or fixed vocabulary).
        return fields.joined(separator: ",")
    }

    // MARK: - export-v1 envelope (shared/specs/export-v1.md §5)

    /// Wrap snapshots in the canonical `export-v1` JSON envelope so files from
    /// macOS and Windows are structurally identical:
    ///
    ///     { "spec": "argus-export", "version": 1, "generated_at": "<iso8601>",
    ///       "tier": "raw|1m|15m", "window": { "start": …, "end": … },
    ///       "host": { "platform": …, "argus_version": … }, "samples": [...] }
    ///
    /// `samples` uses the exact same per-snapshot encoding as `json(from:)`.
    ///
    /// `generatedAt` defaults to "now"; pass an explicit date for deterministic
    /// exports (the golden fixtures pin it).
    public static func exportEnvelopeJSON(
        snapshots: [SystemSnapshot],
        tier: MetricsStore.ExportTier,
        windowStart: Date,
        windowEnd: Date,
        platform: String = "macos",
        argusVersion: String = "0.1.0",
        generatedAt: Date = Date()
    ) throws -> Data {
        let envelope = Envelope(
            spec: "argus-export",
            version: 1,
            generatedAt: generatedAt,
            tier: tier.rawValue,
            window: .init(start: windowStart, end: windowEnd),
            host: .init(platform: platform, argusVersion: argusVersion),
            samples: snapshots
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    /// `argus_<tier>_<start>_<end>.<ext>` with UTC `yyyyMMdd'T'HHmmss'Z'`
    /// timestamps — no colons, safe for every filesystem (export-v1 §4), and
    /// a leading dot on `fileExtension` is stripped.
    public static func suggestedFilename(
        tier: MetricsStore.ExportTier,
        fileExtension: String,
        start: Date,
        end: Date
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"

        var ext = fileExtension
        while ext.hasPrefix(".") {
            ext.removeFirst()
        }

        return "argus_\(tier.rawValue)_\(formatter.string(from: start))_\(formatter.string(from: end)).\(ext)"
    }

    /// Codable mirror of the export-v1 §5 envelope. Private so the published
    /// JSON shape is only produced (and verified) through `exportEnvelopeJSON`.
    private struct Envelope: Codable {
        struct Window: Codable {
            let start: Date
            let end: Date
        }

        struct Host: Codable {
            let platform: String
            let argusVersion: String

            enum CodingKeys: String, CodingKey {
                case platform
                case argusVersion = "argus_version"
            }
        }

        let spec: String
        let version: Int
        let generatedAt: Date
        let tier: String
        let window: Window
        let host: Host
        let samples: [SystemSnapshot]

        enum CodingKeys: String, CodingKey {
            case spec, version, tier, window, host, samples
            case generatedAt = "generated_at"
        }
    }
}
