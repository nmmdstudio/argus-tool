import Foundation

/// The read-only sensor allowlist the privileged helper exposes over XPC.
///
/// SECURITY (ARCHITECTURE.md §7): this protocol is the complete privileged
/// surface. Never add command execution, file writes, or "generic" helpers —
/// every method stays read-only telemetry.
@objc public protocol HelperProtocol {
    /// Version handshake so a stale helper (from an older app version) is
    /// detected and re-registered instead of silently misbehaving.
    func protocolVersion(reply: @escaping (Int) -> Void)

    /// Hardware sensor readings that require root, keyed by sensor/channel name.
    /// TODO(M4): shape this after the ADR-002 sensor spike — enumerate only the
    /// channels that genuinely need elevation; expect a small, fixed dictionary.
    func readHardwareSensors(reply: @escaping ([String: Double]) -> Void)
}

public enum HelperConstants {
    /// The LaunchDaemon mach service name.
    /// TODO(M0): Keep in sync with PRODUCT_BUNDLE_IDENTIFIER in macos/project.yml
    /// and the daemon's launchd label once SMAppService wiring lands.
    public static let machServiceName = "com.example.argus.helper"

    /// Bumped whenever HelperProtocol changes incompatibly; old helpers are rejected.
    public static let currentProtocolVersion = 1
}
