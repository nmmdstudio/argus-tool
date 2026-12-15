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
}
