import ArgusShared
import Foundation

/// Display formatting for live telemetry values.
enum TelemetryFormat {
    private static let bytesPerGiB = 1_073_741_824.0

    /// `"42%"` — clamped to 0...100, no fraction digits so the value doesn't jitter in width.
    static func percent(_ value: Double) -> String {
        let clamped = min(max(value, 0), 100)
        return clamped.formatted(.number.precision(.fractionLength(0))) + "%"
    }

    /// Memory in binary gigabytes, the unit macOS itself reports (a "16 GB" Mac).
    static func gigabytes(_ bytes: UInt64) -> String {
        (Double(bytes) / bytesPerGiB).formatted(.number.precision(.fractionLength(1)))
    }

    static func memoryPercent(_ memory: MemoryMetrics) -> Double {
        guard memory.totalBytes > 0 else { return 0 }
        return min(Double(memory.usedBytes) / Double(memory.totalBytes) * 100, 100)
    }

    /// `"1.2 MB/s"`
    static func byteRate(_ bytesPerSecond: Int) -> String {
        let style = ByteCountFormatStyle(
            style: .decimal,
            allowedUnits: [.kb, .mb, .gb],
            spellsOutZero: false,
            includesActualByteCount: false
        )
        return Int64(max(bytesPerSecond, 0)).formatted(style) + "/s"
    }

    static func celsius(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0))) + " °C"
    }

    /// `"192.168.1.20:48291"`, bracketing IPv6 literals.
    static func endpoint(host: String, port: UInt16) -> String {
        let needsBrackets = host.contains(":") && !host.hasPrefix("[")
        return (needsBrackets ? "[\(host)]" : host) + ":\(port)"
    }

    static func platformName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "macos": "macOS"
        case "ios": "iOS"
        case "windows": "Windows"
        case "linux": "Linux"
        default: raw
        }
    }
}

extension SyncPermission {
    /// Short plain label: `ro` / `rw` (sentence case — never uppercased).
    var badge: String {
        rawValue
    }
}

extension MemoryMetrics.Pressure {
    var label: String {
        switch self {
        case .nominal: "Normal"
        case .warning: "Warning"
        case .critical: "Critical"
        }
    }
}
