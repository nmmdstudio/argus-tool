import Foundation

/// The one and only outbound analytics call Argus ever makes: an active-device
/// heartbeat counting installs by platform (ARCHITECTURE.md §8). No personal,
/// hardware, or usage telemetry — ever.
public enum ActiveDevicePing {
    /// Platforms as spelled in `shared/specs/analytics-ping-v1.md`.
    public enum Platform: String, Sendable, Codable {
        case macOS = "macos"
        case windows
        case ios
        case android
    }

    /// Exactly the fields the spec allows — adding anything here requires a spec
    /// change first (`shared/specs/analytics-ping-v1.md`, ROADMAP M0).
    public struct Payload: Sendable, Equatable, Codable {
        public let installID: UUID
        public let platform: Platform

        public init(installID: UUID, platform: Platform) {
            self.installID = installID
            self.platform = platform
        }

        enum CodingKeys: String, CodingKey {
            case installID = "install_id"
            case platform
        }
    }

    /// Send at most once every 24h (spec throttle).
    public static let throttleInterval: TimeInterval = 24 * 60 * 60

    /// A random UUIDv4 minted once on first launch — never hardware-, MAC-, or
    /// account-derived.
    public static func newInstallID() -> UUID {
        UUID()
    }

    /// Throttle rule: due when never sent, or ≥24h since the last send.
    public static func isDue(lastPingAt: Date?, now: Date = .now) -> Bool {
        guard let lastPingAt else { return true }
        return now.timeIntervalSince(lastPingAt) >= throttleInterval
    }

    // TODO(M4): Delivery — keep it this boring:
    //  - persist installID + lastPingAt locally (UserDefaults or app_config via
    //    MetricsStore); never derive installID from hardware identifiers
    //  - skip entirely when the Settings opt-out is off
    //  - POST the JSON payload to the minimal Cloudflare Worker endpoint (infra/)
    //  - fire-and-forget; never block UI or telemetry on the ping
}
